#!/usr/bin/env bash
# Install the proprietary NVIDIA driver on a Proxmox host.
set -euo pipefail

readonly DRIVER_VERSION=580.196.11
readonly DRIVER_SHA256=cb77267538bfc7823ff14fb1a7834a91e541d8568c93b2ab7ead63f8f7ddea5d
readonly INSTALLER="NVIDIA-Linux-x86_64-${DRIVER_VERSION}-no-compat32.run"
readonly DRIVER_URL="https://download.nvidia.com/XFree86/Linux-x86_64/${DRIVER_VERSION}/${INSTALLER}"
readonly GUIDE=https://devs-guide.github.io/proxmox/docs/setup/gpu/nvidia.md

log() { printf '[setup.gpu.nvidia] %s\n' "$*"; }
die() { printf '[setup.gpu.nvidia][error] %s\n' "$*" >&2; exit 1; }

has_host_gpu() {
  local device driver
  for device in /sys/bus/pci/devices/*; do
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

main() {
  local kernel pve secure_boot package_status
  local -a prerequisites

  case "${1:-}" in
    -h|--help)
      printf 'Usage: setup/gpu/nvidia.sh\n\nInstall NVIDIA %s with DKMS on a Proxmox VE 9 host.\n%s\n' "${DRIVER_VERSION}" "${GUIDE}"
      return
      ;;
  esac
  (($# == 0)) || die "This installer takes no arguments. See ${GUIDE}"
  ((EUID == 0)) || die 'Run from a root shell'

  kernel="$(uname -r)"
  pve="$(pveversion 2>/dev/null)" || die 'Proxmox VE 9 is required'
  [[ "${pve}" == pve-manager/9.* && "${kernel}" == *-pve &&
    "$(dpkg --print-architecture)" == amd64 ]] || die 'An amd64 Proxmox VE 9 host running a PVE kernel is required'
  [[ "$(systemd-detect-virt 2>/dev/null)" == none ]] || die 'Run on the Proxmox host'
  has_host_gpu || die 'No host-owned NVIDIA GPU found'

  exec 9>/run/lock/proxmox-gpu-nvidia.lock
  flock -n 9 || die 'NVIDIA setup is already running'

  if driver_ready; then
    log "NVIDIA ${DRIVER_VERSION} is ready"
    return
  fi
  [[ ! -d /sys/module/nvidia ]] || die "NVIDIA is already loaded. Use a maintenance boot with the driver unloaded. See ${GUIDE}"
  [[ ! -d /sys/module/nouveau ]] || die "Nouveau is loaded. Disable it and reboot before installing. See ${GUIDE}"

  # Debian's packaged driver and its management libraries use nvidia-alternative.
  package_status="$(dpkg-query -W -f='${db:Status-Status}' nvidia-alternative 2>/dev/null || true)"
  case "${package_status}" in
    installed|config-files) die "Remove the Debian NVIDIA packages through APT before using NVIDIA's installer. See ${GUIDE}" ;;
  esac

  prerequisites=(ca-certificates curl build-essential dkms pkg-config "proxmox-headers-${kernel}")
  [[ ! -d /sys/firmware/efi ]] || prerequisites+=(mokutil)
  log "Installing build prerequisites for ${kernel}"
  apt-get -y --no-install-recommends --no-remove install "${prerequisites[@]}" </dev/null ||
    die 'APT could not install the build prerequisites'
  if [[ -d /sys/firmware/efi ]]; then
    secure_boot="$(mokutil --sb-state)" || die 'Unable to determine Secure Boot state'
    [[ "${secure_boot}" == *'SecureBoot disabled'* ]] || die 'Secure Boot requires a trusted signing setup'
  fi

  WORK_DIR="$(mktemp -d)"
  trap 'rm -rf -- "${WORK_DIR}"' EXIT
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
  [[ "$(modinfo -k "${kernel}" -F version nvidia)" == "${DRIVER_VERSION}" ]] ||
    die 'The installed kernel module differs from the selected release. See /var/log/nvidia-installer.log'
  update-initramfs -u -k "${kernel}" || die "Could not update initramfs for ${kernel}"
  log "Installed NVIDIA ${DRIVER_VERSION}. Reboot manually, then run nvidia-smi."
}

main "$@"
