#!/usr/bin/env bash
# Optional NVIDIA monitoring, native drivers, and existing VFIO workflow adapter.
set -euo pipefail

# Runner dependencies are published through their own manifest/declared graph.
FEATURE_RUNNER_FILES=("setup/vm/gpu.sh")
ACTION=setup
TARGET=host
TOOLS_ONLY=0
DRY_RUN=0
YES=0
DISPLAY_LOSS=0
DOCKER=0
RESTART_DOCKER=0
ROOT_PREFIX="${PROXMOX_NVIDIA_ROOT:-}"
SYSFS_ROOT="${ROOT_PREFIX}/sys"
STATE_ROOT="${ROOT_PREFIX}/etc/ansible/proxmox/gpu-passthrough"
FACTS_DIR="${ROOT_PREFIX}/var/lib/proxmox-gpu-nvidia"
PAGES_BASE_URL="${PROXMOX_NVIDIA_PAGES_BASE_URL:-https://devs-guide.github.io/proxmox}"
SCRIPT_SOURCE="${BASH_SOURCE[0]:-}"
TMP_ROOT=""
GPUS=()
VFIO_COUNT=0
KERNEL=""
RESULT=not-ready

log() { printf '[setup.gpu.nvidia] %s\n' "$*"; }
die() { printf '[setup.gpu.nvidia][error] %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Required command missing: $1"; }
cleanup() { [[ -z "${TMP_ROOT}" ]] || rm -rf -- "${TMP_ROOT}"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'printf "[setup.gpu.nvidia][error] Operation failed; packages may be partially applied. Native readiness is not established.\n" >&2' ERR

usage() {
  cat <<'EOF'
Usage: setup/gpu/nvidia.sh [options]
  --tools-only                 Install nvtop and NVIDIA userspace monitoring only
  --dry-run                    Inspect and simulate without changing the system
  --check                      Read-only native package/driver readiness check
  --blacklist                  Delegate all-NVIDIA early VFIO preparation
  --unblacklist                Delegate NVIDIA-only managed host unprepare
  --restore-native             Unprepare managed NVIDIA VFIO state; reboot first
  --target host|guest          Default: PVE 9 host; guest: Debian 13 QEMU/KVM VM
  --docker                     Guest only: configure existing rootful Docker
  --restart-docker             Explicit approval to restart Docker if config changes
  --yes                        Required for ownership changes
  --allow-host-display-loss    Required for --blacklist

Default setup preserves VFIO ownership. No action live-unbinds a GPU or reboots.
Passthrough attachment remains a separate setup/vm/gpu.sh action.
EOF
}

select.action() {
  [[ "${ACTION}" == setup ]] || die 'Choose only one action'
  ACTION="$1"
}
parse() {
  while (($#)); do
    case "$1" in
      --check) select.action check; shift ;;
      --blacklist) select.action blacklist; shift ;;
      --unblacklist) select.action unblacklist; shift ;;
      --restore-native) select.action restore-native; shift ;;
      --target) [[ -n "${2:-}" ]] || die '--target requires host or guest'; TARGET="$2"; shift 2 ;;
      --tools-only) TOOLS_ONLY=1; shift ;;
      --dry-run) DRY_RUN=1; shift ;;
      --yes) YES=1; shift ;;
      --allow-host-display-loss) DISPLAY_LOSS=1; shift ;;
      --docker) DOCKER=1; shift ;;
      --restart-docker) RESTART_DOCKER=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown option: $1" ;;
    esac
  done
  case "${TARGET}" in host|guest) ;; *) die '--target requires host or guest' ;; esac
  if [[ "${ACTION}" != setup && "${ACTION}" != check ]]; then
    [[ "${TARGET}" == host && "${TOOLS_ONLY}" == 0 && "${DOCKER}" == 0 ]] || die 'Ownership actions require host mode without --tools-only or --docker'
    ((YES == 1 || DRY_RUN == 1)) || die 'Ownership changes require --yes'
  fi
  ((DOCKER == 0)) || [[ "${TARGET}" == guest && "${TOOLS_ONLY}" == 0 ]] || die '--docker requires guest native-driver mode'
  ((RESTART_DOCKER == 0 || DOCKER == 1)) || die '--restart-docker requires --docker'
  if ((DOCKER == 1 && DRY_RUN == 0)) && [[ "${ACTION}" == setup ]]; then
    ((RESTART_DOCKER == 1)) || die '--docker requires explicit --restart-docker approval'
  fi
  [[ "${ACTION}" != blacklist ]] || ((DISPLAY_LOSS == 1)) || die '--blacklist requires --allow-host-display-loss'
}

platform() {
  local os_id os_code virtualization version
  need dpkg; need uname; need systemd-detect-virt; need jq
  [[ "$(dpkg --print-architecture)" == amd64 ]] || die 'v1 requires amd64'
  [[ -r "${ROOT_PREFIX}/etc/os-release" ]] || die 'Missing os-release'
  os_id="$(. "${ROOT_PREFIX}/etc/os-release"; printf '%s' "${ID:-}")"
  os_code="$(. "${ROOT_PREFIX}/etc/os-release"; printf '%s' "${VERSION_CODENAME:-}")"
  [[ "${os_id}:${os_code}" == debian:trixie ]] || die 'v1 requires Debian 13/Trixie'
  virtualization="$(systemd-detect-virt --container 2>/dev/null || true)"
  [[ -z "${virtualization}" || "${virtualization}" == none ]] || die 'Run on the PVE host or inside the VM, not a container'
  KERNEL="$(uname -r)"
  if [[ "${TARGET}" == host ]]; then
    need pveversion
    version="$(pveversion)"
    [[ "${version}" == pve-manager/9.* && "${KERNEL}" == *-pve ]] || die 'Host mode requires native PVE 9 and a running PVE kernel'
    [[ "$(systemd-detect-virt --vm 2>/dev/null || true)" == none ]] || die 'Host mode requires a native PVE host'
  else
    virtualization="$(systemd-detect-virt --vm 2>/dev/null || true)"
    [[ "${virtualization}" == kvm || "${virtualization}" == qemu ]] || die 'Guest mode requires a QEMU/KVM VM'
    ! command -v pveversion >/dev/null 2>&1 || die 'Use host mode on a PVE installation'
  fi
  log "target=${TARGET} kernel=${KERNEL} debian=trixie"
}

driver() {
  local path="${SYSFS_ROOT}/bus/pci/devices/$1/driver"
  if [[ -L "${path}" ]]; then basename "$(readlink "${path}")"; else printf 'unbound\n'; fi
}
discover() {
  local path vendor class bdf owner
  GPUS=(); VFIO_COUNT=0
  for path in "${SYSFS_ROOT}"/bus/pci/devices/*; do
    [[ -r "${path}/vendor" && -r "${path}/class" ]] || continue
    vendor="$(cat "${path}/vendor")"; class="$(cat "${path}/class")"
    [[ "${vendor}" == 0x10de && "${class}" == 0x03* ]] || continue
    bdf="${path##*/}"; GPUS+=("${bdf}"); owner="$(driver "${bdf}")"
    [[ "${owner}" != vfio-pci ]] || VFIO_COUNT=$((VFIO_COUNT + 1))
    log "gpu=${bdf} device=$(cat "${path}/device") driver=${owner}"
  done
  ((${#GPUS[@]} > 0)) || die 'No NVIDIA display/compute PCI devices found'
}

record() {
  local devices='[]' bdf versions package version
  for bdf in "${GPUS[@]}"; do
    devices="$(jq -cn --argjson devices "${devices}" --arg bdf "${bdf}" --arg driver "$(driver "${bdf}")" '$devices + [{bdf:$bdf,driver:$driver}]')"
  done
  versions='{}'
  for package in nvtop nvidia-smi libnvidia-ml1 nvidia-kernel-dkms; do
    version="$(dpkg-query -W -f='${Version}' "${package}" 2>/dev/null || true)"
    versions="$(jq -cn --argjson v "${versions}" --arg p "${package}" --arg value "${version}" '$v + {($p):$value}')"
  done
  log "result=${RESULT}"
  if [[ "${ACTION}" == check || "${DRY_RUN}" == 1 ]]; then return; fi
  [[ -n "${TMP_ROOT}" && -d "${TMP_ROOT}" ]] || die 'Result recording requires an initialized private working directory'
  install -d -m 0755 "${FACTS_DIR}"
  jq -n --arg state "${RESULT}" --arg target "${TARGET}" --arg kernel "${KERNEL}" --argjson devices "${devices}" --argjson packages "${versions}" \
    '{schema_version:1,state:$state,target:$target,kernel:$kernel,devices:$devices,packages:$packages}' > "${TMP_ROOT}/result.json"
  install -m 0644 "${TMP_ROOT}/result.json" "${FACTS_DIR}/result.json"
}

candidate() {
  local value
  value="$(apt-cache policy "$1" | awk '$1 == "Candidate:" {print $2; exit}')"
  [[ -n "${value}" && "${value}" != '(none)' ]] || die "No APT candidate for $1; repositories were not changed"
  printf '%s\n' "${value}"
}
driver.origin() {
  local package="$1" version="$2" repositories sources source
  # Match the candidate's index URL to APT's signed Release metadata. A
  # configured third-party NVIDIA/CUDA repository must not silently win.
  repositories="$(apt-cache policy | awk '
    $1 ~ /^[0-9]+$/ && $2 ~ /^https?:/ {url=$2; next}
    $1 == "release" && $0 ~ /(^|[ ,])o=Debian(-Security)?(,|$)/ {print url}')"
  sources="$(apt-cache madison "${package}" | awk -F '|' -v v="${version}" '{gsub(/^[ \t]+|[ \t]+$/, "", $2); if ($2==v) {gsub(/^[ \t]+/, "", $3); split($3,a," "); print a[1]}}')"
  [[ -n "${sources}" ]] || die "Cannot prove Debian origin for ${package}=${version}"
  while IFS= read -r source; do
    [[ -n "${source}" ]] || continue
    printf '%s\n' "${repositories}" | awk -v url="${source}" '$0 == url {found=1} END {exit !found}' \
      || die "Non-Debian origin for ${package}=${version}: ${source}"
  done <<< "${sources}"
}
simulate() {
  local plan
  plan="$(apt-get -s --no-install-recommends install "$@")" || die 'APT simulation failed'
  # Optional tooling must not remove any installed package on a PVE node.
  if awk '$1 == "Remv" {found=1} END {exit !found}' <<< "${plan}"; then
    die "APT proposes removals; refusing installation: ${plan}"
  fi
  if ((TOOLS_ONLY == 1 || VFIO_COUNT > 0)); then
    if awk '$1 == "Inst" && ($2 ~ /^nvidia-.*(dkms|kernel)/ || $2 ~ /^(linux|proxmox|pve)-(image|kernel|headers)/) {found=1} END {exit !found}' <<< "${plan}"; then
      die 'Tools-only APT plan unexpectedly includes a kernel module or kernel/header package'
    fi
  fi
  log "APT plan checked: $*"
}
packages.install() {
  simulate "$@"
  if ((DRY_RUN == 1)); then return; fi
  if ! DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends install "$@"; then
    die 'APT failed; installed packages may be partial. No native-ready result was recorded'
  fi
}

native.guard() {
  local configuration token bdf
  need modprobe
  [[ ! -e "${ROOT_PREFIX}/var/log/nvidia-installer.log" ]] || die 'Foreign NVIDIA .run installation detected; reconcile it before using packaged drivers'
  configuration="$(modprobe --showconfig)"
  if awk '$1 == "options" && ($2 == "vfio-pci" || $2 == "vfio_pci") {for(i=3;i<=NF;i++) if ($i ~ /^ids=./) found=1} END {exit !found}' <<< "${configuration}"; then
    die 'Persistent VFIO IDs are configured; reconcile their owning workflow before native installation'
  fi
  if [[ -r "${ROOT_PREFIX}/proc/cmdline" ]]; then
    for token in $(cat "${ROOT_PREFIX}/proc/cmdline"); do
      case "${token}" in
        vfio-pci.ids=*|vfio_pci.ids=*) die 'Persistent VFIO kernel IDs are configured; restore the owning workflow first' ;;
        module_blacklist=*|modprobe.blacklist=*|rd.driver.blacklist=*)
          case ",${token#*=}," in *,nvidia,*|*,nvidia_current,*|*,nvidia-current,*) die 'NVIDIA is blacklisted on the kernel command line' ;; esac ;;
      esac
    done
  fi
  if awk '$1 == "blacklist" && $2 ~ /^nvidia([-_](current|drm|modeset|uvm|peermem))?([-_](drm|modeset|uvm|peermem))?$/ {found=1}
    $1 == "install" && $2 ~ /^nvidia/ {
      if ($3 ~ /(^|\/)modprobe$/ && $4 == "-i" && $5 ~ /^nvidia-current(-drm|-modeset|-uvm|-peermem)?$/) next
      found=1
    }
    END {exit !found}' <<< "${configuration}"; then
    die 'NVIDIA host-driver blacklist/install override found; use the owning passthrough workflow to restore it'
  fi
  if [[ "${TARGET}" == host && -e "${STATE_ROOT}/host.state" ]]; then
    die 'Managed host preparation exists; explicitly --restore-native after detaching VMs, then reboot'
  fi
  for bdf in "${GPUS[@]}"; do
    token="$(driver "${bdf}")"
    case "${token}" in nvidia|nouveau|unbound) ;; *) die "GPU ${bdf} has unexpected owner ${token}" ;; esac
    [[ ! -s "${SYSFS_ROOT}/bus/pci/devices/${bdf}/driver_override" ]] \
      || [[ "$(cat "${SYSFS_ROOT}/bus/pci/devices/${bdf}/driver_override")" == '(null)' ]] \
      || die "GPU ${bdf} has a driver_override; restore its owning configuration first"
  done
  if [[ -d "${SYSFS_ROOT}/firmware/efi" ]]; then
    need mokutil
    token="$(mokutil --sb-state)" || die 'Cannot establish Secure Boot state'
    [[ "${token}" == *'SecureBoot disabled'* ]] || die 'Secure Boot is enabled or unknown; arrange trusted DKMS signing before native installation (v1 does not enroll keys)'
  fi
}

module.version() {
  modinfo -k "${KERNEL}" -F version nvidia-current 2>/dev/null \
    || modinfo -k "${KERNEL}" -F version nvidia 2>/dev/null
}
dkms.ready() {
  dkms status -k "${KERNEL}" | awk -F: '/^nvidia(-current)?\// && $NF ~ /installed/ {found=1} END {exit !found}'
}
native.check() {
  local bdf pci rest found rows versions modules_version package
  need nvtop; need nvidia-smi; need modinfo; need dkms
  for package in nvtop nvidia-smi libnvidia-ml1 nvidia-kernel-dkms; do
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "${package}" 2>/dev/null)" == installed ]] || return 4
  done
  dkms.ready || return 4
  for bdf in "${GPUS[@]}"; do
    [[ "$(driver "${bdf}")" == nvidia ]] || { log "gpu=${bdf} is not native-ready"; return 4; }
  done
  rows="$(nvidia-smi --query-gpu=pci.bus_id,driver_version,name,temperature.gpu,utilization.gpu,memory.used,memory.total --format=csv,noheader,nounits)" || return 4
  [[ -n "${rows}" ]] || return 4
  for bdf in "${GPUS[@]}"; do
    found=0
    while IFS=, read -r pci rest; do
      pci="$(printf '%s' "${pci}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
      [[ "${pci: -12}" != "${bdf}" ]] || found=1
    done <<< "${rows}"
    ((found == 1)) || { log "NVML did not report ${bdf}"; return 4; }
  done
  modules_version="$(module.version)" || return 4
  versions="$(printf '%s\n' "${rows}" | awk -F, '{gsub(/^[ \t]+|[ \t]+$/, "", $2);print $2}' | sort -u)"
  [[ "${versions}" == "${modules_version}" ]] || { log 'Loaded/userspace/module driver versions differ; reboot or repair required'; return 4; }
  log "NVML: ${rows}"
  RESULT=native-ready
}

passthrough.runner() {
  local local_root="" destination
  if [[ -n "${SCRIPT_SOURCE}" && -f "${SCRIPT_SOURCE}" ]]; then
    local_root="$(cd "$(dirname "${SCRIPT_SOURCE}")/../.." && pwd)"
  fi
  if [[ -n "${local_root}" && -s "${local_root}/${FEATURE_RUNNER_FILES[0]}" ]]; then
    PASSTHROUGH_RUNNER="${local_root}/${FEATURE_RUNNER_FILES[0]}"
  else
    destination="${TMP_ROOT}/${FEATURE_RUNNER_FILES[0]}"
    mkdir -p "$(dirname "${destination}")"
    curl -fsSL "${PAGES_BASE_URL}/${FEATURE_RUNNER_FILES[0]}" -o "${destination}"
    [[ -s "${destination}" ]] || die 'Empty passthrough runner download'
    PASSTHROUGH_RUNNER="${destination}"
  fi
}
ownership() {
  local state="${STATE_ROOT}/host.state" action=unprepare
  local args=()
  if [[ "${ACTION}" == blacklist ]]; then
    action=prepare
    args=(--binding early --blacklist-nvidia --allow-host-display-loss)
  else
    [[ -f "${state}" && ! -L "${state}" ]] || die 'No managed host state; foreign blacklists must be reconciled by their owner'
    jq -e '.format == 4 and (.gpu_function_records | length > 0) and all(.gpu_function_records[]; .vendor_id == "0x10de")' "${state}" >/dev/null \
      || die 'Recovery requires a schema-v4 NVIDIA-only transaction; use the full VM GPU workflow for mixed/legacy state'
  fi
  passthrough.runner
  # The existing all-vendor selector requires display approval even when
  # previewing. --dry-run remains on the delegated command and forbids writes.
  ((YES == 0 && DRY_RUN == 0)) || args+=(--yes)
  ((DRY_RUN == 0)) || args+=(--dry-run)
  PROXMOX_GPU_PAGES_BASE_URL="${PAGES_BASE_URL}" bash "${PASSTHROUGH_RUNNER}" --action "${action}" --release 9.1 --profile linux-compute "${args[@]}"
  if ((DRY_RUN == 1)); then log 'dry-run complete'; return; fi
  RESULT=reboot-required
  record
  log 'Reboot manually before verifying ownership. For native use, rerun default setup after reboot; VM configuration is unchanged.'
}

docker.guard() {
  local config="${ROOT_PREFIX}/etc/docker/daemon.json" repo="${ROOT_PREFIX}/etc/apt/sources.list.d/nvidia-container-toolkit.list"
  need docker; need systemctl
  docker info --format '{{json .SecurityOptions}}' | jq -e 'all(.[]; contains("rootless") | not)' >/dev/null || die 'v1 requires an accessible rootful Docker daemon'
  if [[ -e "${config}" || -L "${config}" ]]; then
    [[ -f "${config}" && ! -L "${config}" ]] || die 'Docker daemon.json must be a regular file'
    jq -e 'type == "object"' "${config}" >/dev/null || die 'Invalid Docker daemon.json'
  fi
  if [[ -e "${repo}" || -L "${repo}" ]]; then
    [[ -f "${repo}" && ! -L "${repo}" ]] && grep -Fqx '# Managed by setup/gpu/nvidia.sh' "${repo}" || die 'Foreign Container Toolkit repository file exists'
  elif [[ -e "${ROOT_PREFIX}/usr/share/keyrings/nvidia-container-toolkit.gpg" ]]; then
    die 'Foreign Container Toolkit keyring exists without the managed repository'
  fi
  [[ ! -L "${ROOT_PREFIX}/usr/share/keyrings/nvidia-container-toolkit.gpg" ]] || die 'Toolkit keyring must not be a symlink'
}
docker.configure() {
  local config="${ROOT_PREFIX}/etc/docker/daemon.json" changed=0 existed=0
  docker.guard
  if [[ "${ACTION}" == check ]]; then
    docker info --format '{{json .Runtimes}}' | jq -e 'has("nvidia")' >/dev/null || return 4
    return
  fi
  ((RESTART_DOCKER == 1 || DRY_RUN == 1)) || die '--docker requires --restart-docker approval before configuring the runtime'
  if ((DRY_RUN == 1)); then log 'dry-run: would install signed stable NVIDIA Container Toolkit repository, configure Docker, and restart only if changed'; return; fi
  need curl; need gpg
  curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey -o "${TMP_ROOT}/toolkit.key"
  gpg --batch --yes --dearmor -o "${TMP_ROOT}/toolkit.gpg" "${TMP_ROOT}/toolkit.key"
  install -d -m 0755 "${ROOT_PREFIX}/usr/share/keyrings" "${ROOT_PREFIX}/etc/apt/sources.list.d"
  install -m 0644 "${TMP_ROOT}/toolkit.gpg" "${ROOT_PREFIX}/usr/share/keyrings/nvidia-container-toolkit.gpg"
  printf '%s\n' '# Managed by setup/gpu/nvidia.sh' 'deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit.gpg] https://nvidia.github.io/libnvidia-container/stable/deb/amd64 /' > "${ROOT_PREFIX}/etc/apt/sources.list.d/nvidia-container-toolkit.list"
  apt-get update
  packages.install nvidia-container-toolkit
  if [[ -f "${config}" ]]; then existed=1; cp -p "${config}" "${TMP_ROOT}/docker.before.json"; else printf '{}\n' > "${TMP_ROOT}/docker.before.json"; fi
  cp -p "${TMP_ROOT}/docker.before.json" "${TMP_ROOT}/docker.after.json"
  nvidia-ctk runtime configure --runtime=docker --config="${TMP_ROOT}/docker.after.json"
  jq -e 'type == "object" and (.runtimes.nvidia | type == "object")' "${TMP_ROOT}/docker.after.json" >/dev/null
  jq -e --slurpfile before "${TMP_ROOT}/docker.before.json" '. as $after |
    ($before[0] | to_entries | all(.[]; .key == "runtimes" or $after[.key] == .value)) and
    ($before[0].runtimes // {} | to_entries | all(.[]; .key == "nvidia" or $after.runtimes[.key] == .value))' \
    "${TMP_ROOT}/docker.after.json" >/dev/null || die 'Toolkit renderer changed unrelated Docker settings'
  if ! diff -q <(jq -S . "${TMP_ROOT}/docker.before.json") <(jq -S . "${TMP_ROOT}/docker.after.json") >/dev/null; then changed=1; fi
  if ((changed == 1)); then
    install -d -m 0755 "$(dirname "${config}")" "${FACTS_DIR}"
    cp -p "${TMP_ROOT}/docker.before.json" "${FACTS_DIR}/docker.before.$(date +%s).json"
    cp -p "${TMP_ROOT}/docker.after.json" "${config}.tmp.$$"
    mv -f "${config}.tmp.$$" "${config}"
    if ! systemctl restart docker; then
      if ((existed == 1)); then cp -p "${TMP_ROOT}/docker.before.json" "${config}"; else rm -f "${config}"; fi
      systemctl restart docker || true
      die 'Docker restart failed; previous daemon configuration restored'
    fi
  fi
  docker info --format '{{json .Runtimes}}' | jq -e 'has("nvidia")' >/dev/null || die 'Docker NVIDIA runtime verification failed'
}

setup.run() {
  local smi_version header driver_version detector bdf device native_packages=()
  if ((TOOLS_ONLY == 0 && VFIO_COUNT == 0)); then native.guard; fi
  if ((VFIO_COUNT > 0)); then log 'VFIO ownership preserved; monitoring tools cannot access assigned GPUs on this host'; fi
  smi_version="$(candidate nvidia-smi)"
  driver.origin nvidia-smi "${smi_version}"
  driver.origin libnvidia-ml1 "${smi_version}"
  # Resolve and simulate the complete native plan before applying any packages.
  if ((TOOLS_ONLY == 0 && VFIO_COUNT == 0)); then
    if [[ "${TARGET}" == host ]]; then header="proxmox-headers-${KERNEL}"; else header="linux-headers-${KERNEL}"; fi
    candidate "${header}" >/dev/null
    driver_version="$(candidate nvidia-kernel-dkms)"
    [[ "${driver_version}" == "${smi_version}" ]] || die 'NVIDIA DKMS and userspace candidates must match exactly'
    driver.origin nvidia-kernel-dkms "${driver_version}"
    driver.origin nvidia-driver-bin "${driver_version}"
    driver.origin libcuda1 "${driver_version}"
    driver.origin firmware-nvidia-gsp "${driver_version}"
    native_packages=("${header}" "nvidia-kernel-dkms=${driver_version}" "nvidia-driver-bin=${driver_version}" "libcuda1=${driver_version}" "firmware-nvidia-gsp=${driver_version}" nvidia-modprobe dkms nvidia-detect)
    simulate nvtop "nvidia-smi=${smi_version}" "libnvidia-ml1=${smi_version}" "${native_packages[@]}"
  fi
  packages.install nvtop "nvidia-smi=${smi_version}" "libnvidia-ml1=${smi_version}"
  if ((TOOLS_ONLY == 1 || VFIO_COUNT > 0)); then
    RESULT=tools-installed
    ((VFIO_COUNT == 0)) || RESULT=vfio-owned
    record; return
  fi
  if ((DRY_RUN == 1)); then
    log 'dry-run: GPU support will be checked with Debian nvidia-detect before driver installation; DKMS build and reboot readiness are not yet proven'
    if ((DOCKER == 1)); then docker.configure; fi
    return
  fi
  packages.install nvidia-detect
  # The detector reports a recommendation per PCI ID. Only the regular Debian
  # driver is supported in v1; legacy/Tesla branches require a separate review.
  for bdf in "${GPUS[@]}"; do
    device="$(cat "${SYSFS_ROOT}/bus/pci/devices/${bdf}/device")"
    detector="$(LC_ALL=C nvidia-detect "10de:${device#0x}")" || die "GPU compatibility detection failed for ${bdf}"
    printf '%s\n' "${detector}"
    printf '%s\n' "${detector}" | awk '$1 == "nvidia-driver" && NF == 1 {found=1} END {exit !found}' \
      || die "${bdf} is not recommended for the regular Debian nvidia-driver; monitoring tools remain installed"
  done
  packages.install "${native_packages[@]}"
  dkms.ready || die "DKMS did not install NVIDIA for ${KERNEL}; inspect its build log before retrying"
  module.version >/dev/null || die 'NVIDIA module unavailable after installation'
  # Never replace a live nouveau/NVIDIA module. Loading an unbound device is safe.
  if ! lsmod | awk '$1 == "nouveau" {found=1} END {exit !found}'; then modprobe nvidia || true; fi
  if native.check; then
    if ((DOCKER == 1)); then docker.configure; fi
  else
    RESULT=reboot-required
    log 'Driver installed but not native-ready in this boot; reboot manually and rerun setup/--check. Docker configuration is deferred.'
  fi
  record
}

main() {
  parse "$@"
  platform
  discover
  ((DOCKER == 0)) || docker.guard
  if [[ "${ACTION}" == check ]]; then
    if ((VFIO_COUNT > 0)); then RESULT=vfio-owned; record; return 4; fi
    native.check || return "$?"
    ((DOCKER == 0)) || docker.configure
    record; return
  fi
  [[ "$(id -u)" == 0 ]] || die 'Run from a root shell'
  need apt-get; need apt-cache; need curl
  TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/proxmox-nvidia.XXXXXX")"
  if [[ "${ACTION}" != setup ]]; then ownership; return; fi
  if ((DRY_RUN == 0)); then
    need flock
    mkdir -p "${ROOT_PREFIX}/run/lock" "${STATE_ROOT}"
    exec 8>"${ROOT_PREFIX}/run/lock/proxmox-gpu-nvidia.lock"
    flock -n 8 || die 'Another NVIDIA setup is active'
    exec 9>"${STATE_ROOT}/feature.lock"
    flock -n 9 || die 'A GPU passthrough mutation is active'
  fi
  setup.run
}

if [[ "${PROXMOX_NVIDIA_SOURCE_ONLY:-0}" != 1 ]]; then main "$@"; fi
