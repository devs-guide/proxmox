#!/usr/bin/env bash
# Install the proprietary NVIDIA driver on a Proxmox host.
set -euo pipefail

FEATURE_SUPPORT_FILES=(
  "setup/gpu/remove.sh"
)

FEATURE_RUNNER_FILES=(
  "setup/vm/gpu.sh"
)

readonly DRIVER_VERSION=580.196.11
readonly DRIVER_SHA256=cb77267538bfc7823ff14fb1a7834a91e541d8568c93b2ab7ead63f8f7ddea5d
readonly INSTALLER="NVIDIA-Linux-x86_64-${DRIVER_VERSION}-no-compat32.run"
readonly DRIVER_URL="https://download.nvidia.com/XFree86/Linux-x86_64/${DRIVER_VERSION}/${INSTALLER}"
readonly PAGES_BASE_URL=https://devs-guide.github.io/proxmox
readonly GUIDE="${PAGES_BASE_URL}/docs/setup/gpu/nvidia.md"
readonly NOUVEAU_CONFIG=/etc/modprobe.d/disable-nouveau.conf
readonly NOUVEAU_SETTINGS=$'blacklist nouveau\noptions nouveau modeset=0'
WORK_DIR=''

log() { printf '[setup.gpu.nvidia] %s\n' "$*"; }
die() { printf '[setup.gpu.nvidia][error] %s\n' "$*" >&2; exit 1; }

has_host_gpu() {
  local pci_devices="$1" device driver
  for device in "${pci_devices}"/*; do
    [[ -r "${device}/vendor" && "$(<"${device}/vendor")" == 0x10de ]] || continue
    case "$(<"${device}/class")" in
      0x03*|0x12*)
        driver="$(readlink "${device}/driver" || true)"
        case "${driver##*/}" in
          ''|nouveau|nvidia) return 0 ;;
        esac
        ;;
    esac
  done
  return 1
}

driver_ready() {
  local gpus

  [[ -r /sys/module/nvidia/version && "$(< /sys/module/nvidia/version)" == "${DRIVER_VERSION}" ]] &&
    [[ "$(modinfo -F license nvidia 2>/dev/null)" == NVIDIA ]] || return 1
  gpus="$(nvidia-smi --list-gpus)" || return 1
  [[ "${gpus}" == 'GPU '* ]] || return 1
  printf '%s\n' "${gpus}"
}

usage() {
  printf '%s\n' \
    'Usage: setup/gpu/nvidia.sh [--host]' \
    '       setup/gpu/nvidia.sh --host --blacklist --yes --allow-host-display-loss' \
    "Install NVIDIA ${DRIVER_VERSION} and nvtop on a Proxmox VE 9 host." \
    '--blacklist prepares NVIDIA GPUs for VFIO passthrough.' \
    "${GUIDE}"
}

run_blacklist() {
  local source="${BASH_SOURCE[0]:-}" runner='' ref="${FEATURE_RUNNER_FILES[0]}"
  if [[ -n "${source}" && -f "${source}" ]]; then
    runner="$(dirname -- "${source}")/../../${ref}"
  fi
  if [[ ! -r "${runner}" ]]; then
    WORK_DIR="$(mktemp -d)" || die 'Could not create the passthrough workspace'
    runner="${WORK_DIR}/gpu.sh"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "${PAGES_BASE_URL}/${ref}" -o "${runner}" || die 'Could not download the VM GPU runner'
    else
      wget -qO "${runner}" "${PAGES_BASE_URL}/${ref}" || die 'Could not download the VM GPU runner'
    fi
  fi

  bash "${runner}" --action prepare --profile linux-compute --binding early \
    --blacklist-nvidia --yes --allow-host-display-loss </dev/null ||
    die 'VM GPU passthrough preparation failed'
  log 'reboot-required: NVIDIA passthrough is prepared. Reboot manually.'
}

install_nvtop() {
  command -v nvtop >/dev/null 2>&1 && return 0
  log 'Installing nvtop'
  apt-get -y --no-install-recommends --no-remove install nvtop </dev/null ||
    die 'APT could not install nvtop'
  command -v nvtop >/dev/null 2>&1 || die 'nvtop is still missing after installation'
}

check_nouveau_config() {
  if [[ -e "${NOUVEAU_CONFIG}" || -L "${NOUVEAU_CONFIG}" ]]; then
    [[ ! -L "${NOUVEAU_CONFIG}" && -f "${NOUVEAU_CONFIG}" &&
      "$(<"${NOUVEAU_CONFIG}")" == "${NOUVEAU_SETTINGS}" ]] ||
      die "Review the existing ${NOUVEAU_CONFIG}. See ${GUIDE}"
  fi
}

update_nvidia_initramfs() {
  local kernel="$1" new_config=''

  check_nouveau_config
  if [[ ! -e "${NOUVEAU_CONFIG}" ]]; then
    new_config="$(mktemp "${NOUVEAU_CONFIG}.XXXXXX")" || die 'Could not stage the Nouveau configuration'
    if ! printf '%s\n' "${NOUVEAU_SETTINGS}" > "${new_config}" ||
      ! chmod 0644 "${new_config}" ||
      ! ln -T -- "${new_config}" "${NOUVEAU_CONFIG}"; then
      rm -f -- "${new_config}"
      die "Could not create ${NOUVEAU_CONFIG}"
    fi
    log "Created ${NOUVEAU_CONFIG}"
  fi

  if ! update-initramfs -u -k "${kernel}"; then
    if [[ -n "${new_config}" && ! -L "${NOUVEAU_CONFIG}" &&
      "${new_config}" -ef "${NOUVEAU_CONFIG}" &&
      "$(<"${NOUVEAU_CONFIG}")" == "${NOUVEAU_SETTINGS}" ]]; then
      rm -f -- "${NOUVEAU_CONFIG}" || log "Could not remove ${NOUVEAU_CONFIG}"
    fi
    [[ -z "${new_config}" ]] || rm -f -- "${new_config}"
    die "Could not update initramfs for ${kernel}. Review the error before rebooting."
  fi
  [[ -z "${new_config}" ]] || rm -f -- "${new_config}"
}

cleanup_driver() (
  local keep_version="$1" source="${BASH_SOURCE[0]:-}" helper=''
  local ref="${FEATURE_SUPPORT_FILES[0]}"
  if [[ -n "${source}" && -f "${source}" ]]; then
    helper="$(dirname -- "${source}")/../../${ref}"
  fi
  if [[ ! -r "${helper}" ]]; then
    WORK_DIR="$(mktemp -d)" || die 'Could not create the cleanup workspace'
    trap 'rm -rf -- "${WORK_DIR}"' EXIT
    helper="${WORK_DIR}/remove.sh"
    if command -v curl >/dev/null 2>&1; then
      curl -fsSL "${PAGES_BASE_URL}/${ref}" -o "${helper}" || die 'Could not download NVIDIA cleanup tooling'
    else
      wget -qO "${helper}" "${PAGES_BASE_URL}/${ref}" || die 'Could not download NVIDIA cleanup tooling'
    fi
  fi
  source "${helper}"
  gpu_remove 0 '' "${keep_version}"
)

driver_installed() {
  local kernel="$1" status
  [[ "$(modinfo -k "${kernel}" -F version nvidia 2>/dev/null)" == "${DRIVER_VERSION}" &&
    "$(modinfo -k "${kernel}" -F license nvidia 2>/dev/null)" == NVIDIA ]] || return 1
  status="$(dkms status -m nvidia -v "${DRIVER_VERSION}" -k "${kernel}" 2>/dev/null)" || return 1
  awk -F ', ' -v driver="nvidia/${DRIVER_VERSION}" -v kernel="${kernel}" \
    '$1 == driver && $2 == kernel && $NF ~ /: installed$/ { found = 1 } END { exit !found }' <<< "${status}"
}

install_driver() {
  local kernel="$1"

  WORK_DIR="$(mktemp -d)" || die 'Could not create the installer workspace'
  log "Downloading NVIDIA ${DRIVER_VERSION}"
  curl -fsSL "${DRIVER_URL}" -o "${WORK_DIR}/${INSTALLER}" || die 'NVIDIA driver download failed'
  (cd "${WORK_DIR}" && printf '%s  %s\n' "${DRIVER_SHA256}" "${INSTALLER}" | sha256sum --check --status) ||
    die 'NVIDIA installer checksum mismatch'

  log "Installing the proprietary NVIDIA driver with DKMS for ${kernel}"
  (
    cd "${WORK_DIR}" || exit 1
    sh "./${INSTALLER}" --ui=none --no-questions --dkms --kernel-module-type=proprietary \
      --no-opengl-files --no-wine-files --no-systemd --skip-module-load \
      --no-allow-installation-with-running-driver --no-rebuild-initramfs </dev/null
  ) ||
    die 'NVIDIA installation failed. See /var/log/nvidia-installer.log'
  driver_installed "${kernel}" ||
    die 'Could not verify the selected driver and DKMS registration. See /var/log/nvidia-installer.log'
}

install_host() {
  local kernel="$1"
  local secure_boot modprobe_config keep_version=''
  local -a prerequisites
  local passthrough_state="${PROXMOX_GPU_STATE_ROOT:-/etc/ansible/proxmox/gpu-passthrough}"
  local passthrough_lock="${PROXMOX_GPU_LOCK_FILE:-${passthrough_state}/feature.lock}"

  mkdir -p -- "$(dirname -- "${passthrough_lock}")"
  exec 8>"${passthrough_lock}"
  flock -n 8 || die 'GPU passthrough preparation is already running'
  has_host_gpu /sys/bus/pci/devices || die 'No host-owned NVIDIA GPU found'

  if driver_ready; then
    install_nvtop
    log "NVIDIA ${DRIVER_VERSION} is ready. Run nvtop in a terminal."
    return
  fi
  [[ ! -d /sys/module/nvidia ]] || die "NVIDIA is already loaded. Use a maintenance boot with the driver unloaded. See ${GUIDE}"
  modprobe_config="$(modprobe --showconfig)" || die 'Could not read module configuration'
  if awk '$1 == "blacklist" && $2 == "nvidia" { found = 1 } END { exit !found }' <<< "${modprobe_config}"; then
    die 'NVIDIA is blacklisted. Restore host ownership through the workflow that configured passthrough.'
  fi
  check_nouveau_config

  if driver_installed "${kernel}"; then
    keep_version="${DRIVER_VERSION}"
  fi
  cleanup_driver "${keep_version}"

  prerequisites=(ca-certificates curl build-essential dkms pkg-config "proxmox-headers-${kernel}")
  [[ ! -d /sys/firmware/efi ]] || prerequisites+=(mokutil)
  log "Installing build prerequisites for ${kernel}"
  apt-get -y --no-install-recommends --no-remove install "${prerequisites[@]}" </dev/null ||
    die 'APT could not install the build prerequisites'
  [[ -r "/lib/modules/${kernel}/build/Makefile" ]] || die "Missing usable headers for ${kernel}"
  command -v dkms >/dev/null 2>&1 || die 'DKMS is still missing after installation'
  if [[ -d /sys/firmware/efi ]]; then
    secure_boot="$(mokutil --sb-state)" || die 'Unable to determine Secure Boot state'
    [[ "${secure_boot}" == *'SecureBoot disabled'* ]] || die 'Secure Boot requires a trusted signing setup'
  fi
  install_nvtop

  if [[ -d /sys/module/nouveau ]]; then
    update_nvidia_initramfs "${kernel}"
    log 'reboot-required: Nouveau will be disabled on the next boot. Reboot manually, then rerun with --host.'
    return
  fi

  if ! driver_installed "${kernel}"; then
    install_driver "${kernel}"
  fi
  update_nvidia_initramfs "${kernel}"
  log "reboot-required: installed NVIDIA ${DRIVER_VERSION}. Reboot manually, then run nvidia-smi and nvtop."
}

main() {
  local explicit_host=0 blacklist=0 yes=0 allow_host_display_loss=0
  local option kernel pve

  for option in "$@"; do
    case "${option}" in
      -h|--help) usage; return ;;
      --host) explicit_host=1 ;;
      --blacklist) blacklist=1 ;;
      --yes) yes=1 ;;
      --allow-host-display-loss) allow_host_display_loss=1 ;;
      --vm) die 'Guest installation is outside this installer. Run --host on a Proxmox node.' ;;
      *) die "Unknown argument ${option}. See --help." ;;
    esac
  done
  if ((blacklist)); then
    ((explicit_host && yes && allow_host_display_loss)) ||
      die '--blacklist requires --host --yes --allow-host-display-loss'
  else
    ((!yes && !allow_host_display_loss)) || die '--yes and --allow-host-display-loss require --blacklist'
  fi
  ((EUID == 0)) || die 'Run from a root shell'

  kernel="$(uname -r)"
  pve="$(pveversion 2>/dev/null)" || die 'Proxmox VE 9 is required'
  [[ "${pve}" == pve-manager/9.* && "${kernel}" == *-pve &&
    "$(dpkg --print-architecture)" == amd64 ]] || die 'An amd64 Proxmox VE 9 host running a PVE kernel is required'
  [[ "$(systemd-detect-virt 2>/dev/null)" == none ]] || die 'Run on the Proxmox host'

  exec 9>/run/lock/proxmox-gpu-nvidia.lock
  flock -n 9 || die 'NVIDIA setup is already running'
  trap 'if [[ -n "${WORK_DIR}" ]]; then rm -rf -- "${WORK_DIR}"; fi' EXIT

  if ((blacklist)); then
    run_blacklist
  else
    install_host "${kernel}"
  fi
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
