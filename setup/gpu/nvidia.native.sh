#!/usr/bin/env bash
# Native monitoring implementation; sourced by the published NVIDIA runner.

checksum.file() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}';
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

device.status() {
  DEVICE_REPORT="$(jq -c --arg bdf "$1" --arg status "$2" 'map(if .bdf == $bdf then .status=$status else . end)' <<< "${DEVICE_REPORT}")"
}

compatibility.select() {
  local release metadata dependency declared bdf id subvendor subdevice chip flavors='["open","proprietary"]' supported=1
  STAGE=compatibility
  DEVICE_REPORT='[]'
  for bdf in "${GPUS[@]}"; do
    DEVICE_REPORT="$(jq -cn --argjson v "${DEVICE_REPORT}" --arg bdf "${bdf}" '$v + [{bdf:$bdf,status:"unverified"}]')"
    if [[ "$(driver "${bdf}")" == vfio-pci ]]; then
      device.status "${bdf}" assigned-elsewhere
      log "gpu=${bdf} assigned elsewhere; excluded from host monitoring"
    fi
  done
  if ((${#HOST_GPUS[@]} == 0)); then RESULT=vfio-owned; return; fi
  jq -e '.schema_version == 1 and (.releases | length > 0)' "${SUPPORT_ROOT}/setup/gpu/nvidia.catalog.json" >/dev/null \
    || die 'Invalid NVIDIA release catalog'
  while IFS= read -r release; do
    supported=1; flavors='["open","proprietary"]'
    metadata="$(jq -r '.supported_gpus' <<< "${release}")"
    declared=0
    for dependency in "${FEATURE_SUPPORT_FILES[@]}"; do
      [[ "${metadata}" != "${dependency}" || "${metadata}" != *.json ]] || declared=1
    done
    ((declared == 1)) || die 'Undeclared GPU metadata dependency'
    metadata="${SUPPORT_ROOT}/${metadata}"
    [[ "$(checksum.file "${metadata}")" == "$(jq -r '.supported_gpus_sha256' <<< "${release}")" ]] || die 'GPU metadata checksum mismatch'
    for bdf in "${HOST_GPUS[@]}"; do
      id="$(cat "${SYSFS_ROOT}/bus/pci/devices/${bdf}/device")"
      subvendor="$(cat "${SYSFS_ROOT}/bus/pci/devices/${bdf}/subsystem_vendor")"
      subdevice="$(cat "${SYSFS_ROOT}/bus/pci/devices/${bdf}/subsystem_device")"
      chip="$(jq -c --arg id "${id}" --arg sv "${subvendor}" --arg sd "${subdevice}" '
        [.chips[] | select((.devid | ascii_downcase) == $id and .legacybranch == null)
          | select((.subvendorid // $sv | ascii_downcase) == $sv and (.subdevid // $sd | ascii_downcase) == $sd)]
        | sort_by([has("subvendorid"), has("subdevid")]) | last // empty' "${metadata}")"
      if [[ -z "${chip}" ]]; then
        device.status "${bdf}" unsupported
        log "gpu=${bdf} pci=10de:${id#0x} is unknown or unsupported by this release"
        supported=0; continue
      fi
      device.status "${bdf}" compatible
      flavors="$(jq -cn --argjson common "${flavors}" --argjson chip "${chip}" '
        ($chip.features | index("kernelopen") != null) as $open |
        ($chip.features | index("gsp_proprietary_supported") != null) as $proprietary |
        $common | map(select((. == "open" and $open) or (. == "proprietary" and ($proprietary or ($open | not)))))')"
      log "gpu=${bdf} pci=10de:${id#0x} name=$(jq -r '.name' <<< "${chip}") compatible_flavors=${flavors}"
    done
    if ((supported == 1)) && [[ "$(jq length <<< "${flavors}")" != 0 ]]; then
      SELECTED_RELEASE="${release}"
      DRIVER_VERSION="$(jq -r '.version' <<< "${release}")"
      MODULE_FLAVOR="$(jq -r '.[0]' <<< "${flavors}")"
      [[ "${DRIVER_VERSION}" =~ ^[0-9]+(\.[0-9]+)+$ ]] || die 'Invalid catalog release version'
      [[ "$(jq -r '.url' <<< "${release}")" == "https://download.nvidia.com/XFree86/Linux-x86_64/${DRIVER_VERSION}/NVIDIA-Linux-x86_64-${DRIVER_VERSION}-no-compat32.run" ]] \
        || die 'Installer URL is not the pinned official NVIDIA release'
      log "selected official NVIDIA release=${DRIVER_VERSION} module_flavor=${MODULE_FLAVOR} host_gpus=${#HOST_GPUS[@]}"
      return
    fi
  done < <(jq -c '.releases[]' "${SUPPORT_ROOT}/setup/gpu/nvidia.catalog.json")
  die 'No reviewed release/module flavor supports the complete host inventory; unknown devices or incompatible proprietary-only/open-only requirements. No assignments were changed'
}

native.guard() {
  local configuration token bdf ids pci hosts
  if [[ "${TARGET}" == host ]]; then
    jq -e 'all(.devices[] | select(.vendor == "nvidia"); .driver == "vfio-pci" or (.assignment.vm_assignments | length == 0))' \
      <<< "${GPU_HOST_INVENTORY}" >/dev/null || die 'A non-VFIO NVIDIA GPU is assigned in VM configuration; reconcile its owning workflow first'
  fi
  need modprobe
  if [[ -e "${ROOT_PREFIX}/var/log/nvidia-installer.log" || -e "${ROOT_PREFIX}/usr/bin/nvidia-installer" ]]; then
    managed.valid || die 'Unmanaged NVIDIA .run installation; reconcile it before this runner takes ownership'
  fi
  configuration="$(modprobe --showconfig)"
  # Reject NVIDIA suppression, but accept Debian's normal module-name aliases.
  if awk '$1 == "blacklist" && $2 ~ /^nvidia([-_].*)?$/ {found=1}
    $1 == "install" && $2 ~ /^nvidia/ {
      if ($3 ~ /(^|\/)modprobe$/ && $4 == "-i" && $5 ~ /^nvidia-current(-drm|-modeset|-uvm|-peermem)?$/) next
      found=1
    } END {exit !found}' <<< "${configuration}"; then
    die 'NVIDIA blacklist/install override found; reconcile its owning workflow first'
  fi
  ids="$(awk '$1 == "options" && ($2 == "vfio-pci" || $2 == "vfio_pci") {for(i=3;i<=NF;i++) if ($i ~ /^ids=/) print substr($i,5)}' <<< "${configuration}")"
  if [[ -r "${ROOT_PREFIX}/proc/cmdline" ]]; then
    for token in $(cat "${ROOT_PREFIX}/proc/cmdline"); do
      case "${token}" in
        vfio-pci.ids=*|vfio_pci.ids=*) ids="${ids},${token#*=}" ;;
        module_blacklist=*|modprobe.blacklist=*|rd.driver.blacklist=*)
          case ",${token#*=}," in *,nvidia,*|*,nvidia_current,*|*,nvidia-current,*) die 'NVIDIA is blacklisted on the kernel command line' ;; esac ;;
      esac
    done
  fi
  for bdf in "${HOST_GPUS[@]}"; do
    token="$(driver "${bdf}")"
    case "${token}" in nvidia|nouveau|unbound) ;; *) die "gpu=${bdf} has unexpected owner ${token}" ;; esac
    pci="$(cat "${SYSFS_ROOT}/bus/pci/devices/${bdf}/device")"
    if printf '%s\n' "${ids}" | tr ',\n' '  ' | awk -v id="10de:${pci#0x}" '{for(i=1;i<=NF;i++) {split($i,fields,":"); if(tolower(fields[1] ":" fields[2])==id) found=1}} END {exit !found}'; then
      die "gpu=${bdf} has persistent VFIO IDs; reconcile its owning workflow first"
    fi
    [[ ! -s "${SYSFS_ROOT}/bus/pci/devices/${bdf}/driver_override" ]] \
      || [[ "$(cat "${SYSFS_ROOT}/bus/pci/devices/${bdf}/driver_override")" == '(null)' ]] \
      || die "gpu=${bdf} has a driver_override; reconcile its owner first"
  done
  if [[ "${TARGET}" == host && -e "${STATE_ROOT}/host.state" ]]; then
    hosts="$(printf '%s\n' "${HOST_GPUS[@]}" | jq -Rsc 'split("\n") | map(select(length > 0))')"
    jq -e --argjson hosts "${hosts}" '.format == 4 and (.gpu_function_records | type == "array") and
      all(.gpu_function_records[]; (.bdf | type == "string") and (.bdf as $bdf | $hosts | index($bdf) == null))' \
      "${STATE_ROOT}/host.state" >/dev/null || die 'Managed passthrough preparation conflicts with host GPUs or has an unknown format; reconcile its owning workflow first'
  fi
  if [[ -d "${SYSFS_ROOT}/firmware/efi" ]]; then
    need mokutil
    token="$(mokutil --sb-state)" || die 'Cannot establish Secure Boot state'
    [[ "${token}" == *'SecureBoot disabled'* ]] || die 'Secure Boot is enabled or unknown; trusted DKMS signing must be arranged first'
  fi
}

managed.valid() {
  [[ -f "${FACTS_DIR}/installation.json" && ! -L "${FACTS_DIR}/installation.json" ]] &&
    jq -e '.schema_version == 1 and .source == "nvidia-official-run" and
      (.release | type == "string") and (.module_flavor == "open" or .module_flavor == "proprietary")' "${FACTS_DIR}/installation.json" >/dev/null
}

module.version() { modinfo -k "${KERNEL}" -F version nvidia 2>/dev/null; }
dkms.ready() {
  dkms status -m nvidia -v "${DRIVER_VERSION}" -k "${KERNEL}" | awk -F ', ' -v v="nvidia/${DRIVER_VERSION}" -v k="${KERNEL}" \
    '$1 == v && $2 == k && $NF ~ /: installed$/ {found=1} END {exit !found}'
}

native.check() {
  local cmd bdf rows pci version minor rest found loaded license client
  STAGE=verification
  ((${#HOST_GPUS[@]} > 0)) || { log 'No host-owned NVIDIA GPU is available'; return 4; }
  for bdf in "${HOST_GPUS[@]}"; do device.status "${bdf}" failed; done
  for cmd in nvidia-smi modinfo dkms; do
    command -v "${cmd}" >/dev/null 2>&1 || { log "Missing ${cmd}"; return 4; }
  done
  if [[ "${ACTION}" != setup ]]; then command -v nvtop >/dev/null 2>&1 || { log 'Missing nvtop'; return 4; }; fi
  dkms.ready || { log "No NVIDIA ${DRIVER_VERSION} DKMS installation for running kernel ${KERNEL}"; return 4; }
  [[ "$(module.version)" == "${DRIVER_VERSION}" ]] || { log 'On-disk module version differs from selected release'; return 4; }
  loaded="$(cat "${SYSFS_ROOT}/module/nvidia/version" 2>/dev/null)" || { log 'NVIDIA module is not loaded'; return 4; }
  [[ "${loaded}" == "${DRIVER_VERSION}" ]] || { log 'Loaded module differs from selected release; reboot/repair required'; return 4; }
  license="$(modinfo -k "${KERNEL}" -F license nvidia)" || return 4
  [[ -r "${ROOT_PREFIX}/proc/driver/nvidia/version" ]] || return 4
  if [[ "${MODULE_FLAVOR}" == proprietary ]]; then
    [[ "${license}" == NVIDIA ]] || { log 'Wrong on-disk module flavor'; return 4; }
    ! grep -q 'Open Kernel Module' "${ROOT_PREFIX}/proc/driver/nvidia/version" || return 4
  else
    [[ "${license}" == *MIT* && "${license}" == *GPL* ]] || { log 'Wrong on-disk module flavor'; return 4; }
    grep -q 'Open Kernel Module' "${ROOT_PREFIX}/proc/driver/nvidia/version" || return 4
  fi
  client="$(nvidia-smi --version | awk -F: '$1 ~ /^[[:space:]]*NVIDIA-SMI version[[:space:]]*$/ {gsub(/[[:space:]]/, "", $2);print $2}')" || return 4
  [[ "${client}" == "${DRIVER_VERSION}" ]] || { log 'NVIDIA-SMI userspace differs from selected release'; return 4; }
  rows="$(nvidia-smi --query-gpu=pci.bus_id,driver_version,minor_number,name,temperature.gpu,utilization.gpu,memory.used,memory.total --format=csv,noheader,nounits)" \
    || { log 'NVML initialization failed (device access or userspace mismatch)'; return 4; }
  [[ -n "${rows}" && -c "${ROOT_PREFIX}/dev/nvidiactl" ]] || { log 'NVML returned no devices or NVIDIA control device is missing'; return 4; }
  for bdf in "${HOST_GPUS[@]}"; do
    found=0
    if [[ "$(driver "${bdf}")" != nvidia ]]; then device.status "${bdf}" failed; log "gpu=${bdf} is not using nvidia"; return 4; fi
    while IFS=, read -r pci version minor rest; do
      pci="$(printf '%s' "${pci}" | tr '[:upper:]' '[:lower:]' | tr -d ' ')"
      version="${version// /}"; minor="${minor// /}"
      [[ "${pci: -12}" == "${bdf}" ]] || continue
      [[ "${version}" == "${DRIVER_VERSION}" && "${minor}" =~ ^[0-9]+$ ]] || return 4
      [[ -c "${ROOT_PREFIX}/dev/nvidia${minor}" ]] || { log "gpu=${bdf} device node missing"; return 4; }
      found=1
    done <<< "${rows}"
    ((found == 1)) || { device.status "${bdf}" failed; log "NVML did not report gpu=${bdf}"; return 4; }
    device.status "${bdf}" available
  done
  log "NVML: ${rows}"
  RESULT=native-ready
}

monitor.run() {
  STAGE=monitor
  # Open /dev/tty, not the pipe from which bash may still be reading this runner.
  if ! ( : < /dev/tty ) 2>/dev/null; then die '--monitor requires a controlling terminal'; fi
  nvtop < /dev/tty > /dev/tty 2>&1
}

packages.conflicts() {
  local package status plan name rest found
  log 'Inspecting installed NVIDIA packages for reconciliation'
  CONFLICT_PACKAGES=()
  while IFS=$'\t' read -r package status; do
    [[ "${status}" == installed || "${status}" == config-files ]] || continue
    name="${package%%:*}"
    case "${name}" in
      nvidia-driver*|nvidia-kernel*|nvidia-open*|nvidia-smi|nvidia-modprobe|nvidia-persistenced|nvidia-alternative|nvidia-egl*|nvidia-vulkan*|nvidia-vdpau*|nvidia-cuda*|nvidia-tesla*|libnvidia-*|libcuda1|libcuda1-*|libnvcuvid1|libnvcuvid1-*|libnvoptix1|libgl1-nvidia*|libegl1-nvidia*|libgles1-nvidia*|libgles2-nvidia*|libglx-nvidia*|xserver-xorg-video-nvidia*|firmware-nvidia-gsp*) CONFLICT_PACKAGES+=("${package}") ;;
    esac
  done < <(dpkg-query -W -f='${binary:Package}\t${db:Status-Status}\n')
  ((${#CONFLICT_PACKAGES[@]} > 0)) || return 0
  log "Checking APT reconciliation plan: ${CONFLICT_PACKAGES[*]}"
  plan="$(apt-get -s purge "${CONFLICT_PACKAGES[@]}")" || die 'Cannot simulate conflicting NVIDIA package removal'
  while read -r status package rest; do
    [[ "${status}" == Remv || "${status}" == Purg ]] || continue
    found=0
    for name in "${CONFLICT_PACKAGES[@]}"; do [[ "${name}" != "${package}" ]] || found=1; done
    ((found == 1)) || die "NVIDIA reconciliation would remove unrelated package ${package}"
  done <<< "${plan}"
  if awk '$1 == "Inst" {found=1} END {exit !found}' <<< "${plan}"; then die 'NVIDIA reconciliation unexpectedly installs packages'; fi
  log "Conflicting NVIDIA packages to remove: ${CONFLICT_PACKAGES[*]}"
}

log.begin() {
  install -d -m 0700 "${FACTS_DIR}"
  RUN_LOG="$(mktemp -d "${FACTS_DIR}/run.XXXXXX")"
  MUTATING=1
  dpkg-query -W -f='${binary:Package}\t${Version}\t${db:Status-Status}\n' > "${RUN_LOG}/packages.before.tsv"
  printf '%s\n' "${SELECTED_RELEASE}" > "${RUN_LOG}/release.json"
  printf '%s\n' "${CONFLICT_PACKAGES[@]:-}" > "${RUN_LOG}/packages.remove.txt"
  log "Evidence and build logs: ${RUN_LOG}"
}

installer.extract() {
  local archive="${TMP_ROOT}/nvidia.run"
  STAGE=download
  log "Downloading and verifying official NVIDIA ${DRIVER_VERSION}; evidence: ${RUN_LOG}"
  curl -fsSL "$(jq -r '.url' <<< "${SELECTED_RELEASE}")" -o "${archive}" || die 'Official NVIDIA installer download failed'
  [[ "$(checksum.file "${archive}")" == "$(jq -r '.sha256' <<< "${SELECTED_RELEASE}")" ]] || die 'NVIDIA installer checksum mismatch'
  STAGE=extraction
  sh "${archive}" --extract-only --target "${TMP_ROOT}/driver" > "${RUN_LOG}/extract.log" 2>&1 || die 'NVIDIA installer extraction failed'
}

nouveau.prepare() {
  local path="${ROOT_PREFIX}/etc/modprobe.d/proxmox-nvidia-native.conf"
  local expected=$'# Managed by setup/gpu/nvidia.sh\nblacklist nouveau\noptions nouveau modeset=0'
  if [[ -e "${path}" || -L "${path}" ]]; then
    [[ -f "${path}" && ! -L "${path}" && "$(cat "${path}")" == "${expected}" ]] || die "Foreign or modified ${path}; refusing replacement"
    cp -p "${path}" "${RUN_LOG}/nouveau.before.conf"
  else
    printf 'absent\n' > "${RUN_LOG}/nouveau.before.state"
  fi
  install -d -m 0755 "$(dirname "${path}")"
  printf '%s\n' "${expected}" > "${TMP_ROOT}/nouveau.conf"
  install -m 0644 "${TMP_ROOT}/nouveau.conf" "${path}"
  STAGE=initramfs
  if ! update-initramfs -u -k "${KERNEL}" > "${RUN_LOG}/initramfs.log" 2>&1; then
    if [[ -e "${RUN_LOG}/nouveau.before.conf" ]]; then cp -p "${RUN_LOG}/nouveau.before.conf" "${path}"; else rm -f "${path}"; fi
    die 'Initramfs update failed; previous Nouveau configuration restored; inspect the boot image before rebooting'
  fi
}

setup.run() {
  local header bdf nouveau=0 sources flavor_path loaded
  CONFLICT_PACKAGES=()
  if ((TOOLS_ONLY == 1)) || ((${#HOST_GPUS[@]} == 0)); then
    # nvtop dynamically loads NVML. Do not overwrite a vendor driver's userspace
    # with Debian's older libraries just to install a monitoring application.
    if [[ "${TARGET}" == host ]]; then host.dependencies --tools-only; else packages.install nvtop; fi
    RESULT=tools-installed
    ((${#HOST_GPUS[@]} > 0)) || RESULT=vfio-owned
    log 'Monitoring application installed only; NVIDIA driver/NVML readiness is not established. Run default setup for native monitoring'
    record; return
  fi
  compatibility.select
  native.guard
  if [[ "${TARGET}" == host && "${GPU_PROFILE}" != monitor ]]; then
    host.dependencies --dry-run --profile "${GPU_PROFILE}"
  fi
  # A missing prerequisite is an installation task, not a driver-readiness
  # failure. Do not invoke the DKMS-dependent check on a fresh host.
  if command -v dkms >/dev/null 2>&1 && native.check; then
    log 'Selected NVIDIA stack is already ready; no driver replacement required'
    if [[ "${TARGET}" == host ]]; then host.dependencies --no-nvidia-build; else packages.install nvtop; fi
    if ((DOCKER == 1)); then docker.configure; fi
    record; return
  fi
  if ! command -v dkms >/dev/null 2>&1; then
    log 'DKMS is not installed; default setup will install dkms with the build prerequisites'
  fi
  STAGE=preflight
  loaded="$(cat "${SYSFS_ROOT}/module/nvidia/version" 2>/dev/null || true)"
  [[ -z "${loaded}" ]] || die "NVIDIA ${loaded} is already loaded but not ready for this plan; replacement requires a maintenance boot with NVIDIA unloaded. No driver was unloaded"
  if [[ "${TARGET}" == host ]]; then header="proxmox-headers-${KERNEL}"; else header="linux-headers-${KERNEL}"; fi
  STAGE=header-lookup
  log "Resolving matching running-kernel headers: ${header}"
  candidate "${header}" >/dev/null
  log 'Matching header candidate found'
  STAGE=package-planning
  packages.conflicts
  if [[ "${TARGET}" == host ]]; then
    host.dependencies --dry-run
  else
    simulate nvtop "${header}" build-essential dkms pkg-config libglvnd-dev
  fi
  for bdf in "${HOST_GPUS[@]}"; do [[ "$(driver "${bdf}")" != nouveau ]] || nouveau=1; done
  if lsmod | awk '$1 == "nouveau" {found=1} END {exit !found}'; then nouveau=1; fi
  if ((DRY_RUN == 1)); then
    log "dry-run: official ${DRIVER_VERSION} ${MODULE_FLAVOR}; build for ${KERNEL}; reconcile listed NVIDIA packages; register DKMS"
    log "dry-run: Nouveau loaded=${nouveau}; prepare suppression/initramfs and request a manual reboot if loaded; compilation and monitoring remain unproven"
    if ((DOCKER == 1)); then docker.configure; fi
    record; return
  fi
  log.begin
  STAGE=prerequisites
  log "Installing prerequisites, including dkms and ${header}"
  if [[ "${TARGET}" == host ]]; then
    host.dependencies
  else
    packages.install nvtop "${header}" build-essential dkms pkg-config libglvnd-dev
  fi
  command -v dkms >/dev/null 2>&1 || die 'APT completed but the dkms executable is still missing'
  [[ "$(dpkg-query -W -f='${db:Status-Status}' dkms 2>/dev/null)" == installed ]] || die 'APT completed but the dkms package is not installed'
  log 'DKMS and build prerequisites installed; continuing with the NVIDIA driver'
  installer.extract
  STAGE=build
  log "Compiling NVIDIA ${DRIVER_VERSION} ${MODULE_FLAVOR} modules for ${KERNEL}; log: ${RUN_LOG}/build.log"
  sources="${ROOT_PREFIX}/lib/modules/${KERNEL}/build"
  [[ -r "${sources}/Makefile" ]] || die "Missing usable headers in ${sources}"
  flavor_path=kernel
  [[ "${MODULE_FLAVOR}" != open ]] || flavor_path=kernel-open
  # Compile in the extracted archive. This does not register/install/unload a
  # module and proves kernel compatibility before suppressing Nouveau.
  make -C "${TMP_ROOT}/driver/${flavor_path}" -j2 "SYSSRC=${sources}" "SYSOUT=${sources}" "KERNEL_UNAME=${KERNEL}" modules \
    > "${RUN_LOG}/build.log" 2>&1 || die "NVIDIA ${DRIVER_VERSION} does not build for ${KERNEL}; see ${RUN_LOG}/build.log; Nouveau configuration was not changed"
  if ((nouveau == 1)); then
    STAGE=boot-preparation
    nouveau.prepare
    RESULT=reboot-required
    log 'Build verified. Reboot manually to release Nouveau, then rerun this published script to install NVIDIA and verify monitoring'
    record; return
  fi
  STAGE=reconciliation
  # Revalidate immediately before applying; no broad purge or autoremove.
  packages.conflicts
  if ((${#CONFLICT_PACKAGES[@]} > 0)); then
    apt-get -y purge "${CONFLICT_PACKAGES[@]}" > "${RUN_LOG}/remove.log" 2>&1 || die 'NVIDIA package reconciliation failed; inspect removal log'
  fi
  STAGE=installation
  # Mark the transaction before invoking the installer so a failed installation
  # remains attributable to this runner rather than mistaken for a foreign run.
  jq -n --arg v "${DRIVER_VERSION}" --arg f "${MODULE_FLAVOR}" \
    '{schema_version:1,source:"nvidia-official-run",release:$v,module_flavor:$f}' > "${FACTS_DIR}/installation.json"
  (cd "${TMP_ROOT}/driver" && ./nvidia-installer --ui=none --no-questions --dkms "--kernel-module-type=${MODULE_FLAVOR}" \
    --no-opengl-files --no-wine-files --no-systemd --no-distro-scripts --skip-module-load \
    --no-allow-installation-with-running-driver --no-rebuild-initramfs "--log-file-name=${RUN_LOG}/installer.log") \
    > "${RUN_LOG}/install.stdout.log" 2>&1 || die 'Official NVIDIA installation failed; see retained installer logs; rerun after resolving the reported cause'
  dkms.ready || die "Installer did not register NVIDIA DKMS for running kernel ${KERNEL}"
  [[ "$(module.version)" == "${DRIVER_VERSION}" ]] || die 'Installed module version differs from selected release'
  STAGE=initramfs
  depmod -a "${KERNEL}"
  update-initramfs -u -k "${KERNEL}" > "${RUN_LOG}/initramfs.log" 2>&1 || die 'NVIDIA initramfs update failed'
  STAGE=module-load
  modprobe nvidia || die 'NVIDIA module could not be loaded; inspect kernel/signing logs'
  # NVML/nvidia-modprobe creates the dynamically numbered NVIDIA device nodes.
  if native.check; then
    if ((DOCKER == 1)); then docker.configure; fi
    record
  else
    RESULT=not-ready; record
    die 'Driver installation completed but live GPU monitoring failed; inspect retained logs and device outcomes'
  fi
}

host.dependencies() {
  local -a options=(--vendor nvidia --profile "${GPU_PROFILE}")
  local option dry=0
  for option in "$@"; do [[ "${option}" != --dry-run ]] || dry=1; done
  if ((DRY_RUN == 1 && dry == 0)); then options+=(--dry-run); fi
  python3 "${SUPPORT_ROOT}/cli/gpu/host.py" dependencies "${options[@]}" "$@" > "${TMP_ROOT}/dependencies.json" \
    || die 'Shared NVIDIA dependency resolution/installation failed; inspect the preceding diagnostic'
}
