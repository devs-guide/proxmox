#!/usr/bin/env bash
# NVIDIA-only common platform/bootstrap functions. Sourcing performs no action.

nvidia.atomic_json() {
  local value="$1" path="$2" temporary
  [[ ! -L "${path}" ]] || die "Refusing symlink state file: ${path}"
  install -d -m 0755 "$(dirname "${path}")"
  temporary="$(mktemp "$(dirname "${path}")/.nvidia-json.XXXXXX")"
  printf '%s\n' "${value}" > "${temporary}"
  chmod 0644 "${temporary}"
  mv -f "${temporary}" "${path}"
}

nvidia.lock() {
  [[ "$(id -u)" == 0 ]] || die 'Run from a root shell'
  need flock
  mkdir -p "${ROOT_PREFIX}/run/lock" "${STATE_ROOT}"
  exec 8>"${ROOT_PREFIX}/run/lock/proxmox-gpu-nvidia.lock"
  flock -n 8 || die 'Another NVIDIA setup/dependency mutation is active'
  exec 9>"${STATE_ROOT}/feature.lock"
  flock -n 9 || die 'A GPU passthrough mutation is active'
}

nvidia.bootstrap_tools() {
  local readonly="$1" command
  local -a missing=()
  for command in jq curl; do
    command -v "${command}" >/dev/null 2>&1 || missing+=("${command}")
  done
  ((${#missing[@]} > 0)) || return 0
  [[ "${readonly}" == 0 ]] || die "Missing bootstrap tools: ${missing[*]}; run default NVIDIA setup to install them"
  log "Installing NVIDIA bootstrap tools: ${missing[*]}"
  packages.install "${missing[@]}"
  for command in "${missing[@]}"; do
    need "${command}"
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "${command}" 2>/dev/null)" == installed ]] || die "APT completed but ${command} is not installed"
  done
}

nvidia.fetch() {
  local relative="$1" destination="$2"
  mkdir -p "$(dirname "${destination}")"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "${PAGES_BASE_URL}/${relative}" -o "${destination}" || die "Cannot download ${relative}"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "${destination}" "${PAGES_BASE_URL}/${relative}" || die "Cannot download ${relative}"
  else
    die 'curl or wget is required to fetch NVIDIA dependencies'
  fi
  [[ -s "${destination}" ]] || die "Empty dependency ${relative}"
}

nvidia.entry() {
  local entry="$1" source_path="$2" local_root="" relative readonly=1 status=0
  shift 2
  NV_ENTRY="${entry}"
  ROOT_PREFIX="${PROXMOX_NVIDIA_ROOT:-}"
  SYSFS_ROOT="${ROOT_PREFIX}/sys"
  STATE_ROOT="${ROOT_PREFIX}/etc/ansible/proxmox/gpu-passthrough"
  GPU_FACTS_DIR="${ROOT_PREFIX}/var/lib/proxmox-gpu"
  PAGES_BASE_URL="${PROXMOX_NVIDIA_PAGES_BASE_URL:-https://devs-guide.github.io/proxmox}"
  TARGET=host; ACTION=setup; DRY_RUN=0; TOOLS_ONLY=0; KERNEL=""; STAGE=discovery
  GPUS=(); HOST_GPUS=(); VFIO_COUNT=0
  NV_INVENTORY_STDOUT=0; NV_INVENTORY_OUTPUT=""; NV_DEPENDENCY_CHECK=0
  ERROR_MESSAGE=""; NV_DEPENDENCY_CHANGED=0
  log() { printf '[setup.gpu.%s] %s\n' "${NV_ENTRY}" "$*" >&2; }
  die() { ERROR_MESSAGE="$*"; printf '[setup.gpu.%s][error] stage=%s %s\n' "${NV_ENTRY}" "${STAGE}" "$*" >&2; exit 1; }
  need() { command -v "$1" >/dev/null 2>&1 || die "Required command missing: $1"; }
  while (($#)); do
    case "$1" in
      --stdout) [[ "${entry}" == inventory && -z "${NV_INVENTORY_OUTPUT}" ]] || die '--stdout requires inventory without --output'; NV_INVENTORY_STDOUT=1; shift ;;
      --output) [[ "${entry}" == inventory && "${NV_INVENTORY_STDOUT}" == 0 && -n "${2:-}" ]] || die '--output requires inventory and a path'; NV_INVENTORY_OUTPUT="$2"; shift 2 ;;
      --dry-run) [[ "${entry}" == dependencies && "${NV_DEPENDENCY_CHECK}" == 0 ]] || die 'Choose --dry-run or --check for dependencies'; DRY_RUN=1; shift ;;
      --check) [[ "${entry}" == dependencies && "${DRY_RUN}" == 0 ]] || die 'Choose --dry-run or --check for dependencies'; NV_DEPENDENCY_CHECK=1; shift ;;
      -h|--help)
        printf 'Usage: setup/gpu/%s.sh ' "${entry}"
        if [[ "${entry}" == inventory ]]; then printf '[--stdout | --output PATH]\n'; else printf '[--dry-run | --check]\n'; fi
        return ;;
      *) die "Unknown option: $1" ;;
    esac
  done
  if [[ "${entry}" == dependencies && "${DRY_RUN}" == 0 && "${NV_DEPENDENCY_CHECK}" == 0 ]]; then readonly=0; fi
  if [[ -f "${source_path}" ]]; then local_root="$(cd "$(dirname "${source_path}")/../.." && pwd)"; fi
  TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/proxmox-nvidia-${entry}.XXXXXX")"
  trap 'nvidia.entry_cleanup $?' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [[ -n "${local_root}" && -s "${local_root}/setup/gpu/bootstrap.sh" ]]; then
    SUPPORT_ROOT="${local_root}"
    for relative in "${FEATURE_SUPPORT_FILES[@]}"; do [[ -s "${SUPPORT_ROOT}/${relative}" ]] || die "Missing declared dependency ${relative}"; done
  else
    SUPPORT_ROOT="${TMP_ROOT}/support"
    for relative in "${FEATURE_SUPPORT_FILES[@]}"; do nvidia.fetch "${relative}" "${SUPPORT_ROOT}/${relative}"; done
  fi
  # Both are sourceable libraries; their standalone guards do not run here.
  [[ "${entry}" == inventory ]] || source "${SUPPORT_ROOT}/setup/gpu/inventory.sh"
  [[ "${entry}" == dependencies ]] || source "${SUPPORT_ROOT}/setup/gpu/dependencies.sh"
  nvidia.platform
  if ((readonly == 0)); then nvidia.lock; fi
  if [[ "${entry}" == dependencies ]]; then
    nvidia.inventory.scan
    ((${#HOST_GPUS[@]} > 0)) || die 'No host-owned NVIDIA GPU is available; driver prerequisites were not installed'
  fi
  nvidia.bootstrap_tools "${readonly}"
  nvidia.inventory.collect
  if [[ "${entry}" == inventory ]]; then
    if ((NV_INVENTORY_STDOUT == 0)); then
      nvidia.lock
      nvidia.inventory.save "${NV_INVENTORY_OUTPUT:-${GPU_FACTS_DIR}/inventory.json}"
    fi
    printf '%s\n' "${NV_INVENTORY_JSON}"
    return
  fi
  ((${#HOST_GPUS[@]} > 0)) || die 'No host-owned NVIDIA GPU is available; driver prerequisites were not installed'
  STAGE=package-planning
  dependencies.prepare build
  if ((DRY_RUN == 1)); then
    printf '%s\n' "${NV_DEPENDENCY_PLAN}"
  elif ((NV_DEPENDENCY_CHECK == 1)); then
    printf '%s\n' "${NV_DEPENDENCY_PLAN}"
    ((${#NV_DEPENDENCY_MISSING[@]} == 0)) || { log "Missing NVIDIA prerequisites: ${NV_DEPENDENCY_MISSING[*]}"; return 4; }
    dependencies.verify build
  else
    nvidia.inventory.save
    dependencies.install build
    nvidia.inventory.collect
    nvidia.inventory.save
    printf '%s\n' "${NV_DEPENDENCY_PLAN}"
  fi
}

nvidia.entry_cleanup() {
  local status="$1"
  trap - EXIT
  if ((status != 0)); then
    printf '[setup.gpu][error] exit=%s stage=%s: %s\n' "${status}" "${STAGE:-initialization}" "${ERROR_MESSAGE:-NVIDIA prerequisites are not ready}" >&2
    if [[ "${NV_ENTRY:-}" == dependencies && "${DRY_RUN:-1}" == 0 && "${NV_DEPENDENCY_CHECK:-1}" == 0 && "${STAGE:-}" == prerequisites ]]; then
      dependencies.result failed "${ERROR_MESSAGE:-Dependency installation failed}" || true
    fi
  fi
  [[ -z "${TMP_ROOT:-}" ]] || rm -rf -- "${TMP_ROOT}"
  [[ -z "${NVIDIA_BOOTSTRAP_TMP:-}" ]] || rm -rf -- "${NVIDIA_BOOTSTRAP_TMP}"
  exit "${status}"
}

nvidia.platform() {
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

