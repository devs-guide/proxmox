#!/usr/bin/env bash
# Pure PCI discovery shared by host monitoring and passthrough adapters.

gpu.sysfs_value() {
  local bdf="$1" name="$2" fallback="${3:-}"
  local path="${SYSFS_ROOT}/bus/pci/devices/${bdf}/${name}"
  if [[ -r "${path}" ]]; then tr -d '\n' < "${path}"; else printf '%s\n' "${fallback}"; fi
}

gpu.device_driver() {
  local link="${SYSFS_ROOT}/bus/pci/devices/$1/driver"
  if [[ -L "${link}" ]]; then basename "$(readlink "${link}")"; else printf 'unbound\n'; fi
}

gpu.device_group() {
  local link="${SYSFS_ROOT}/bus/pci/devices/$1/iommu_group"
  [[ -L "${link}" ]] || return 1
  basename "$(readlink "${link}")"
}

gpu.inventory_vm_assignments() {
  local slot="$1" config_file="" owner="" line="" assignments='[]'
  local key value addresses address normalized found
  [[ -d "${PVE_ROOT}/qemu-server" ]] || { printf '%s\n' "${assignments}"; return; }
  shopt -s nullglob
  for config_file in "${PVE_ROOT}/qemu-server/"*.conf; do
    owner="$(basename "${config_file}" .conf)"
    while IFS= read -r line; do
      [[ "${line}" == *:* ]] || continue
      key="${line%%:*}"
      read -r key <<< "${key}"
      [[ "${key}" =~ ^hostpci[0-9]+$ ]] || continue
      value="${line#*:}"
      read -r value <<< "${value}"
      value="${value%$'\r'}"
      addresses="${value%%,*}"
      addresses="${addresses#host=}"
      found=0
      while IFS= read -r address; do
        normalized="${address%.*}"
        case "${normalized}" in
          ??:??) normalized="0000:${normalized}" ;;
        esac
        [[ "${normalized,,}" != "${slot,,}" ]] || found=1
      done < <(printf '%s\n' "${addresses}" | tr ';' '\n')
      if ((found == 1)); then
          assignments="$(jq -c --arg vmid "${owner}" --arg value "${line}" \
            '. + [{vmid:($vmid|tonumber),value:$value}]' <<< "${assignments}")"
      fi
    done < "${config_file}"
  done
  shopt -u nullglob
  printf '%s\n' "${assignments}"
}

gpu.function_json() {
  local bdf="$1" group="" driver="" subsystem_vendor="" subsystem_device="" numa=""
  group="$(gpu.device_group "${bdf}" || true)"
  driver="$(gpu.device_driver "${bdf}")"
  subsystem_vendor="$(gpu.sysfs_value "${bdf}" subsystem_vendor '')"
  subsystem_device="$(gpu.sysfs_value "${bdf}" subsystem_device '')"
  numa="$(gpu.sysfs_value "${bdf}" numa_node '')"
  jq -cn \
    --arg bdf "${bdf}" \
    --arg class "$(gpu.sysfs_value "${bdf}" class unknown)" \
    --arg vendor "$(gpu.sysfs_value "${bdf}" vendor unknown)" \
    --arg device "$(gpu.sysfs_value "${bdf}" device unknown)" \
    --arg subsystem_vendor "${subsystem_vendor}" \
    --arg subsystem_device "${subsystem_device}" \
    --arg driver "${driver}" \
    --arg iommu_group "${group}" \
    --arg numa_node "${numa}" \
    --arg boot_vga "$(gpu.sysfs_value "${bdf}" boot_vga 0)" \
    --arg reset_supported "$([[ -e "${SYSFS_ROOT}/bus/pci/devices/${bdf}/reset" ]] && printf 1 || printf 0)" \
    '{bdf:$bdf,class:$class,vendor_id:$vendor,device_id:$device,
      subsystem_vendor_id:(if $subsystem_vendor=="" then null else $subsystem_vendor end),
      subsystem_device_id:(if $subsystem_device=="" then null else $subsystem_device end),
      driver:$driver,iommu_group:(if $iommu_group=="" then null else $iommu_group end),
      numa_node:(if $numa_node=="" or $numa_node=="-1" then null else ($numa_node|tonumber) end),
      boot_vga:($boot_vga=="1"),reset_supported:($reset_supported=="1")}'
}

gpu.capture_inventory() {
  local path="" bdf="" class="" slot="" seen="" function_path="" function_bdf=""
  local functions='[]' displays='[]' gpus='[]' assignments='[]'
  local -a function_paths=()

  shopt -s nullglob
  for path in "${SYSFS_ROOT}/bus/pci/devices/"*; do
    bdf="$(basename "${path}")"
    class="$(gpu.sysfs_value "${bdf}" class unknown)"
    [[ "${class}" == 0x03* ]] || continue
    slot="${bdf%.*}"
    [[ " ${seen} " != *" ${slot} "* ]] || continue
    seen="${seen:+${seen} }${slot}"
    function_paths=("${SYSFS_ROOT}/bus/pci/devices/${slot}."*)
    functions='[]'
    displays='[]'
    while IFS= read -r function_path; do
      [[ -n "${function_path}" ]] || continue
      function_bdf="$(basename "${function_path}")"
      functions="$(jq -c --argjson item "$(gpu.function_json "${function_bdf}")" \
        '. + [$item]' <<< "${functions}")"
      [[ "$(gpu.sysfs_value "${function_bdf}" class unknown)" == 0x03* ]] \
        && displays="$(jq -c --arg bdf "${function_bdf}" '. + [$bdf]' <<< "${displays}")"
    done < <(printf '%s\n' "${function_paths[@]}" | sort)
    assignments="$(gpu.inventory_vm_assignments "${slot}")"
    gpus="$(jq -c \
      --arg slot "${slot}" \
      --argjson display_bdfs "${displays}" \
      --argjson functions "${functions}" \
      --argjson vm_assignments "${assignments}" \
      '. + [{slot:$slot,display_bdfs:$display_bdfs,functions:$functions,
              boot_vga:($functions|any(.boot_vga)),
              reset_supported:($functions|all(.reset_supported)),
              vm_assignments:$vm_assignments}]' <<< "${gpus}")"
  done
  shopt -u nullglob
  INVENTORY_JSON="$(jq -cn --argjson gpus "${gpus}" '{gpus:$gpus}')"
}


if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  SYSFS_ROOT="${PROXMOX_GPU_SYSFS_ROOT:-/sys}"
  PVE_ROOT="${PROXMOX_GPU_PVE_ROOT:-/etc/pve}"
  gpu.capture_inventory
  printf '%s\n' "${INVENTORY_JSON}"
fi
