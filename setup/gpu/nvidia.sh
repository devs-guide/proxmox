#!/usr/bin/env bash
# Optional NVIDIA monitoring, native drivers, and existing VFIO workflow adapter.
set -euo pipefail

# Runner dependencies are published through their own manifest/declared graph.
FEATURE_RUNNER_FILES=("setup/vm/gpu.sh")
FEATURE_SUPPORT_FILES=(
  "setup/gpu/nvidia.native.sh"
  "setup/gpu/nvidia.catalog.json"
  "setup/gpu/nvidia.supported-gpus.json"
  "setup/gpu/bootstrap.sh"
  "cli/gpu/host.py"
  "cli/gpu/discovery.sh"
  "setup/gpu/profiles.catalog.json"
)
ACTION=setup
TARGET=host
TOOLS_ONLY=0
GPU_PROFILE=monitor
GPU_HOST_SAVE=0
GPU_HOST_INVENTORY='{}'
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
STAGE=discovery
ERROR_MESSAGE=""
INSTALLER_REVISION="3"
HOST_GPUS=()
DEVICE_REPORT='[]'
SELECTED_RELEASE='{}'
DRIVER_VERSION=""
MODULE_FLAVOR=""
SUPPORT_ROOT=""
MUTATING=0
RUN_LOG=""

log() { printf '[setup.gpu.nvidia] %s\n' "$*"; }
die() { ERROR_MESSAGE="$*"; RESULT=failed; printf '[setup.gpu.nvidia][error] stage=%s %s\n' "${STAGE}" "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Required command missing: $1"; }
cleanup() {
  local status=$?
  trap - EXIT
  if ((GPU_HOST_SAVE == 1)); then
    local shared_state="${RESULT}"
    local -a changed=()
    ((status == 0)) || shared_state=failed
    if ((MUTATING == 1)) || { [[ -s "${TMP_ROOT}/dependencies.json" ]] && jq -e '.would_change == true' "${TMP_ROOT}/dependencies.json" >/dev/null; }; then changed=(--changed); fi
    python3 "${SUPPORT_ROOT}/cli/gpu/host.py" finish --state "${shared_state}" --stage "${STAGE}" --error "${ERROR_MESSAGE}" "${changed[@]}" >/dev/null || {
      printf '[setup.gpu.nvidia][error] Could not refresh shared GPU facts\n' >&2
      ((status != 0)) || status=1
    }
  fi
  if ((status != 0)); then
    printf '[setup.gpu.nvidia][error] exit=%s stage=%s: %s\n' "${status}" "${STAGE}" "${ERROR_MESSAGE:-Native readiness was not established}" >&2
    if ((MUTATING == 1)); then
      RESULT=failed
      record || true
      printf '[setup.gpu.nvidia][error] inspect %s; installation may be partial\n' "${RUN_LOG}" >&2
    fi
  fi
  [[ -z "${TMP_ROOT}" ]] || rm -rf -- "${TMP_ROOT}"
  exit "${status}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

usage() {
  cat <<'EOF'
Usage: setup/gpu/nvidia.sh [options]
  --tools-only                 Install nvtop only; preserve NVIDIA driver/NVML
  --profile monitor|cuda       Monitoring by default; compute requires a reviewed compatible profile
  --dry-run                    Inspect and simulate without changing the system
  --check                      Read-only live driver/NVML readiness check
  --monitor                    Check readiness and open nvtop on the terminal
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
      --monitor) select.action monitor; shift ;;
      --blacklist) select.action blacklist; shift ;;
      --unblacklist) select.action unblacklist; shift ;;
      --restore-native) select.action restore-native; shift ;;
      --target) [[ -n "${2:-}" ]] || die '--target requires host or guest'; TARGET="$2"; shift 2 ;;
      --tools-only) TOOLS_ONLY=1; shift ;;
      --profile) [[ -n "${2:-}" ]] || die '--profile requires monitor or cuda'; GPU_PROFILE="$2"; shift 2 ;;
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
  case "${GPU_PROFILE}" in monitor|cuda) ;; *) die '--profile requires monitor or cuda' ;; esac
  [[ "${GPU_PROFILE}" == monitor || ( "${TARGET}" == host && "${TOOLS_ONLY}" == 0 && "${ACTION}" == setup ) ]] || die 'CUDA profile requires host setup without --tools-only'
  if [[ "${ACTION}" != setup && "${ACTION}" != check && "${ACTION}" != monitor ]]; then
    [[ "${TARGET}" == host && "${TOOLS_ONLY}" == 0 && "${DOCKER}" == 0 ]] || die 'Ownership actions require host mode without --tools-only or --docker'
    ((YES == 1 || DRY_RUN == 1)) || die 'Ownership changes require --yes'
  fi
  ((DOCKER == 0)) || [[ "${TARGET}" == guest && "${TOOLS_ONLY}" == 0 ]] || die '--docker requires guest native-driver mode'
  ((RESTART_DOCKER == 0 || DOCKER == 1)) || die '--restart-docker requires --docker'
  if ((DOCKER == 1 && DRY_RUN == 0)) && [[ "${ACTION}" == setup ]]; then
    ((RESTART_DOCKER == 1)) || die '--docker requires explicit --restart-docker approval'
  fi
  [[ "${ACTION}" != monitor || ( "${TOOLS_ONLY}" == 0 && "${DRY_RUN}" == 0 && "${DOCKER}" == 0 ) ]] || die '--monitor cannot combine with --tools-only, --dry-run or --docker'
  [[ "${ACTION}" != blacklist ]] || ((DISPLAY_LOSS == 1)) || die '--blacklist requires --allow-host-display-loss'
}

platform() {
  local os_id os_code virtualization version
  need dpkg; need uname; need systemd-detect-virt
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
  GPUS=(); HOST_GPUS=(); VFIO_COUNT=0
  if [[ "${TARGET}" == host && "${GPU_HOST_INVENTORY}" != '{}' ]]; then
    while IFS= read -r bdf; do
      GPUS+=("${bdf}"); owner="$(driver "${bdf}")"
      if [[ "${owner}" == vfio-pci ]]; then VFIO_COUNT=$((VFIO_COUNT + 1)); else HOST_GPUS+=("${bdf}"); fi
      log "gpu=${bdf} device=$(cat "${SYSFS_ROOT}/bus/pci/devices/${bdf}/device") driver=${owner}"
    done < <(jq -r '.devices[] | select(.vendor == "nvidia") | .bdf' <<< "${GPU_HOST_INVENTORY}")
    ((${#GPUS[@]} > 0)) || die 'No NVIDIA display/compute PCI devices found'
    return
  fi
  for path in "${SYSFS_ROOT}"/bus/pci/devices/*; do
    [[ -r "${path}/vendor" && -r "${path}/class" ]] || continue
    vendor="$(cat "${path}/vendor")"; class="$(cat "${path}/class")"
    [[ "${vendor}" == 0x10de && "${class}" == 0x03* ]] || continue
    bdf="${path##*/}"; GPUS+=("${bdf}"); owner="$(driver "${bdf}")"
    if [[ "${owner}" == vfio-pci ]]; then VFIO_COUNT=$((VFIO_COUNT + 1)); else HOST_GPUS+=("${bdf}"); fi
    log "gpu=${bdf} device=$(cat "${path}/device") driver=${owner}"
  done
  ((${#GPUS[@]} > 0)) || die 'No NVIDIA display/compute PCI devices found'
}

record() {
  local devices='[]' bdf status versions='{}' package version
  for bdf in "${GPUS[@]}"; do
    status="$(jq -r --arg bdf "${bdf}" '.[] | select(.bdf == $bdf) | .status' <<< "${DEVICE_REPORT}")"
    [[ -n "${status}" ]] || status=unverified
    [[ "$(driver "${bdf}")" != vfio-pci ]] || status=assigned-elsewhere
    devices="$(jq -cn --argjson v "${devices}" --arg bdf "${bdf}" --arg driver "$(driver "${bdf}")" --arg status "${status}" '$v + [{bdf:$bdf,driver:$driver,status:$status}]')"
  done
  for package in nvtop nvidia-smi libnvidia-ml1 nvidia-kernel-dkms; do
    version="$(dpkg-query -W -f='${Version}' "${package}" 2>/dev/null || true)"
    versions="$(jq -cn --argjson v "${versions}" --arg p "${package}" --arg value "${version}" '$v + {($p):$value}')"
  done
  log "result=${RESULT} stage=${STAGE} kernel=${KERNEL} release=${DRIVER_VERSION:-unselected} flavor=${MODULE_FLAVOR:-unselected}"
  if [[ "${ACTION}" == check || "${ACTION}" == monitor || "${DRY_RUN}" == 1 ]]; then return; fi
  [[ -n "${TMP_ROOT}" && -d "${TMP_ROOT}" ]] || die 'Result recording requires an initialized private working directory'
  install -d -m 0755 "${FACTS_DIR}"
  jq -n --arg state "${RESULT}" --arg stage "${STAGE}" --arg error "${ERROR_MESSAGE}" \
    --arg revision "${INSTALLER_REVISION}" --arg observed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg target "${TARGET}" --arg kernel "${KERNEL}" --arg release "${DRIVER_VERSION}" --arg flavor "${MODULE_FLAVOR}" \
    --argjson devices "${devices}" --argjson packages "${versions}" \
    '{schema_version:2,installer_revision:$revision,observed_at:$observed_at,state:$state,stage:$stage,error:$error,target:$target,kernel:$kernel,source:"nvidia-official-run",release:$release,module_flavor:$flavor,devices:$devices,packages:$packages}' > "${TMP_ROOT}/result.json"
  install -m 0644 "${TMP_ROOT}/result.json" "${FACTS_DIR}/result.json.new"
  mv -f "${FACTS_DIR}/result.json.new" "${FACTS_DIR}/result.json"
}

candidate() {
  local value policy status
  # Read all producer output. An early-exiting consumer can SIGPIPE apt-cache
  # under pipefail and terminate setup before prerequisites are installed.
  if policy="$(apt-cache policy "$1")"; then :; else
    status=$?
    die "APT candidate query failed for $1 (exit=${status})"
  fi
  value="$(awk '$1 == "Candidate:" && !found {value=$2; found=1} END {print value}' <<< "${policy}")"
  [[ -n "${value}" && "${value}" != '(none)' ]] || die "No APT candidate for $1; repositories were not changed"
  printf '%s\n' "${value}"
}

simulate() {
  local plan
  log "Checking APT installation plan: $*"
  plan="$(apt-get -s --no-install-recommends install "$@")" || die 'APT simulation failed'
  # Optional tooling must not remove any installed package on a PVE node.
  if awk '$1 == "Remv" || $1 == "Purg" {found=1} END {exit !found}' <<< "${plan}"; then
    die "APT proposes removals; refusing installation: ${plan}"
  fi
  if awk '$1 == "Inst" && ($2 ~ /^nvidia-.*(dkms|kernel)/ || $2 ~ /^(nvidia-smi|libnvidia-ml1)(:|$)/) {found=1} END {exit !found}' <<< "${plan}"; then
    die 'APT would introduce packaged NVIDIA driver components into the vendor-managed stack'
  fi
  if ((TOOLS_ONLY == 1 || ${#HOST_GPUS[@]} == 0)); then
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

support.load() {
  local local_root="" relative destination
  if [[ -n "${SCRIPT_SOURCE}" && -f "${SCRIPT_SOURCE}" ]]; then
    local_root="$(cd "$(dirname "${SCRIPT_SOURCE}")/../.." && pwd)"
  fi
  if [[ -n "${local_root}" && -s "${local_root}/${FEATURE_SUPPORT_FILES[0]}" ]]; then
    SUPPORT_ROOT="${local_root}"
  else
    SUPPORT_ROOT="${TMP_ROOT}/support"
    for relative in "${FEATURE_SUPPORT_FILES[@]}"; do
      destination="${SUPPORT_ROOT}/${relative}"
      mkdir -p "$(dirname "${destination}")"
      if command -v curl >/dev/null 2>&1; then
        curl -fsSL "${PAGES_BASE_URL}/${relative}" -o "${destination}" || die "Cannot download ${relative}"
      else
        wget -qO "${destination}" "${PAGES_BASE_URL}/${relative}" || die "Cannot download ${relative}"
      fi
      [[ -s "${destination}" ]] || die "Empty dependency ${relative}"
    done
  fi
  # This file is part of the same declared, published feature dependency graph.
  source "${SUPPORT_ROOT}/${FEATURE_SUPPORT_FILES[0]}"
  source "${SUPPORT_ROOT}/setup/gpu/bootstrap.sh"
}

main() {
  parse "$@"
  platform
  TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/proxmox-nvidia.XXXXXX")"
  if [[ "${ACTION}" == setup || "${ACTION}" == check || "${ACTION}" == monitor ]]; then support.load; fi
  if [[ "${TARGET}" == host && ( "${ACTION}" == setup || "${ACTION}" == check || "${ACTION}" == monitor ) ]]; then
    local readonly=1
    [[ "${ACTION}" != setup || "${DRY_RUN}" != 0 ]] || readonly=0
    gpu.bootstrap.tools "${readonly}" || die 'Shared GPU bootstrap tools are unavailable'
    GPU_HOST_INVENTORY="$(python3 "${SUPPORT_ROOT}/cli/gpu/host.py" inventory --stdout)" || die 'Shared GPU discovery failed'
  fi
  need jq; need curl
  discover
  ((DOCKER == 0)) || docker.guard
  if [[ "${ACTION}" == check || "${ACTION}" == monitor ]]; then
    compatibility.select
    if ! native.check; then RESULT=not-ready; record; return 4; fi
    ((DOCKER == 0)) || docker.configure
    record
    if [[ "${ACTION}" == monitor ]]; then monitor.run; fi
    return
  fi
  [[ "$(id -u)" == 0 ]] || die 'Run from a root shell'
  need apt-get; need apt-cache
  if [[ "${ACTION}" != setup ]]; then ownership; return; fi
  if ((DRY_RUN == 0)); then
    need flock
    mkdir -p "${ROOT_PREFIX}/run/lock" "${STATE_ROOT}"
    exec 8>"${ROOT_PREFIX}/run/lock/proxmox-gpu-nvidia.lock"
    flock -n 8 || die 'Another NVIDIA setup is active'
    if [[ "${TARGET}" == host && -z "${PROXMOX_GPU_LOCK_FD:-}" ]]; then
      exec 7>"${ROOT_PREFIX}/run/lock/proxmox-gpu.lock"
      flock -n 7 || die 'Another GPU setup/dependency mutation is active'
      export PROXMOX_GPU_LOCK_FD=7
      exec 9>"${STATE_ROOT}/feature.lock"
      flock -n 9 || die 'A GPU passthrough mutation is active'
    elif [[ "${TARGET}" != host ]]; then
      exec 9>"${STATE_ROOT}/feature.lock"
      flock -n 9 || die 'A GPU passthrough mutation is active'
    fi
    [[ "${TARGET}" != host ]] || GPU_HOST_SAVE=1
  fi
  setup.run
}

if [[ "${PROXMOX_NVIDIA_SOURCE_ONLY:-0}" != 1 ]]; then main "$@"; fi
