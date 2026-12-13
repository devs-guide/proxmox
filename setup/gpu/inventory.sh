#!/usr/bin/env bash
# NVIDIA PCI facts for driver setup and future Ansible collection.
# Sourcing defines functions only; no VM configuration is read.

nvidia.inventory.scan() {
  local path vendor class owner bdf
  GPUS=(); HOST_GPUS=(); VFIO_COUNT=0
  for path in "${SYSFS_ROOT}"/bus/pci/devices/*; do
    [[ -r "${path}/vendor" && -r "${path}/class" ]] || continue
    vendor="$(cat "${path}/vendor")"; class="$(cat "${path}/class")"
    [[ "${vendor}" == 0x10de && "${class}" == 0x03* ]] || continue
    bdf="${path##*/}"; GPUS+=("${bdf}")
    owner="$(nvidia.inventory.driver "${bdf}")"
    if [[ "${owner}" == vfio-pci ]]; then VFIO_COUNT=$((VFIO_COUNT + 1)); else HOST_GPUS+=("${bdf}"); fi
  done
}

nvidia.inventory.driver() {
  local path="${SYSFS_ROOT}/bus/pci/devices/$1/driver"
  if [[ -L "${path}" ]]; then basename "$(readlink "${path}")"; else printf 'unbound\n'; fi
}

nvidia.inventory.collect() {
  local devices='[]' packages='{}' nodes='[]' bdf path value package version node character readable
  local vendor_id device_id subsystem_vendor_id subsystem_device_id
  nvidia.inventory.scan
  for bdf in "${GPUS[@]}"; do
    path="${SYSFS_ROOT}/bus/pci/devices/${bdf}"
    vendor_id="$(cat "${path}/vendor")"; device_id="$(cat "${path}/device")"
    subsystem_vendor_id="$(cat "${path}/subsystem_vendor" 2>/dev/null || true)"
    subsystem_device_id="$(cat "${path}/subsystem_device" 2>/dev/null || true)"
    devices="$(jq -cn --argjson v "${devices}" --arg bdf "${bdf}" --arg vendor "${vendor_id}" --arg device "${device_id}" \
      --arg sv "${subsystem_vendor_id}" --arg sd "${subsystem_device_id}" --arg driver "$(nvidia.inventory.driver "${bdf}")" \
      '$v + [{bdf:$bdf,vendor_id:$vendor,device_id:$device,subsystem_vendor_id:(if $sv=="" then null else $sv end),subsystem_device_id:(if $sd=="" then null else $sd end),driver:$driver,host_owned:($driver!="vfio-pci")}]')"
  done
  for package in dkms nvtop build-essential nvidia-smi libnvidia-ml1 nvidia-kernel-dkms; do
    version="$(dpkg-query -W -f='${Version}' "${package}" 2>/dev/null || true)"
    packages="$(jq -cn --argjson v "${packages}" --arg name "${package}" --arg version "${version}" '$v + {($name):(if $version=="" then null else $version end)}')"
  done
  for node in "${ROOT_PREFIX}"/dev/nvidia*; do
    [[ -e "${node}" ]] || continue
    character=false; readable=false
    [[ ! -c "${node}" ]] || character=true
    [[ ! -r "${node}" ]] || readable=true
    nodes="$(jq -cn --argjson v "${nodes}" --arg path "/dev/${node##*/}" --argjson character "${character}" --argjson readable "${readable}" \
      '$v + [{path:$path,character_device:$character,readable:$readable}]')"
  done
  value="$(cat "${SYSFS_ROOT}/module/nvidia/version" 2>/dev/null || true)"
  NV_INVENTORY_JSON="$(jq -cn --arg observed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg kernel "${KERNEL}" --arg target "${TARGET}" \
    --arg pve "$(pveversion 2>/dev/null || true)" --arg loaded "${value}" --argjson devices "${devices}" --argjson packages "${packages}" --argjson nodes "${nodes}" \
    '{schema_version:1,vendor:"nvidia",observed_at:$observed_at,host:{target:$target,pve_version:$pve,debian_codename:"trixie",kernel:$kernel},devices:($devices|sort_by(.bdf)),device_nodes:$nodes,packages:$packages,loaded_module_version:(if $loaded=="" then null else $loaded end)}')"
}

nvidia.inventory.save() {
  local destination="${1:-${ROOT_PREFIX}/var/lib/proxmox-gpu/inventory.json}"
  nvidia.atomic_json "${NV_INVENTORY_JSON}" "${destination}"
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]:-}" == "$0" ]]; then
  set -euo pipefail
FEATURE_SUPPORT_FILES=(
  "setup/gpu/bootstrap.sh"
  "setup/gpu/dependencies.sh"
)
  NVIDIA_ENTRY_SOURCE="${BASH_SOURCE[0]:-}"
  NVIDIA_BOOTSTRAP_TMP="$(mktemp -d "${TMPDIR:-/tmp}/nvidia-bootstrap.XXXXXX")"
  trap 'rm -rf -- "${NVIDIA_BOOTSTRAP_TMP}"' EXIT
  if [[ -f "${NVIDIA_ENTRY_SOURCE}" && -s "$(dirname "${NVIDIA_ENTRY_SOURCE}")/bootstrap.sh" ]]; then
    source "$(dirname "${NVIDIA_ENTRY_SOURCE}")/bootstrap.sh"
  else
    NVIDIA_BASE="${PROXMOX_NVIDIA_PAGES_BASE_URL:-https://devs-guide.github.io/proxmox}"
    if command -v curl >/dev/null 2>&1; then curl -fsSL "${NVIDIA_BASE}/setup/gpu/bootstrap.sh" -o "${NVIDIA_BOOTSTRAP_TMP}/bootstrap.sh"
    else wget -qO "${NVIDIA_BOOTSTRAP_TMP}/bootstrap.sh" "${NVIDIA_BASE}/setup/gpu/bootstrap.sh"; fi
    source "${NVIDIA_BOOTSTRAP_TMP}/bootstrap.sh"
  fi
  nvidia.entry inventory "${NVIDIA_ENTRY_SOURCE}" "$@"
fi
