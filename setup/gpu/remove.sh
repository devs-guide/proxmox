#!/usr/bin/env bash
# Remove a confirmed conflicting NVIDIA installation from a Proxmox host.
set -euo pipefail

gpu_remove_error() {
  printf '[setup.gpu.remove][error] %s\n' "$*" >&2
  exit 1
}

gpu_remove_apt_plan() {
  local simulation action token rest package
  local -a removals=()
  simulation="$(LC_ALL=C apt-get "${apt_options[@]}" -s purge -- "${targets[@]}")" ||
    gpu_remove_error 'APT could not simulate NVIDIA cleanup'
  while read -r action token rest; do
    case "${action}" in
      Inst|Conf) gpu_remove_error "Unexpected APT action: ${action} ${token} ${rest}" ;;
      Remv|Purg)
        package="${apt_names["${token}"]:-}"
        [[ -n "${package}" && -n "${approved["${package}"]:-}" ]] ||
          gpu_remove_error "APT proposes removing an unrelated package: ${token}"
        removals+=("${action} ${package} ${versions["${package}"]}")
        ;;
    esac
  done <<< "${simulation}"
  (("${#removals[@]}" > 0)) || gpu_remove_error 'APT did not report any removals'
  printf '%s\n' "${removals[@]}" | LC_ALL=C sort -u
}

gpu_remove_inventory() {
  local rows package name architecture version status owner=''
  rows="$(dpkg-query -W -f='${binary:Package}\t${Package}\t${Architecture}\t${Version}\t${db:Status-Status}\n')" ||
    gpu_remove_error 'Could not read the dpkg package inventory'
  if [[ -e "${marker}" || -L "${marker}" ]]; then
    owner="$(dpkg-query -S /usr/lib/nvidia/alternate-install-present 2>/dev/null)" ||
      gpu_remove_error "Unowned NVIDIA alternate-install marker: ${marker}"
    [[ "${owner%%: *}" == nvidia-installer-cleanup || "${owner%%: *}" == nvidia-installer-cleanup:"${native_arch}" ]] ||
      gpu_remove_error "Unexpected owner for ${marker}: ${owner}"
  fi

  while IFS=$'\t' read -r package name architecture version status; do
    case "${status}" in
      installed|config-files|unpacked|half-installed|half-configured|triggers-awaited|triggers-pending) ;;
      *) continue ;;
    esac
    case "${name}" in
      nvidia-installer-cleanup|nvidia-alternative|nvidia-smi|libnvidia-ml1|nvidia-driver|nvidia-driver-*|nvidia-kernel-dkms|nvidia-kernel-open-dkms|nvidia-open-kernel-dkms)
        targets+=("${package}")
        ;;
      glx-alternative-nvidia|glx-diversions|nvidia-legacy-check)
        [[ -n "${owner:-}" ]] || continue
        ;;
      *) continue ;;
    esac
    apt_names["${package}"]="${package}"
    apt_names["${name}:${architecture}"]="${package}"
    case "${architecture}" in
      "${native_arch}"|all) apt_names["${name}"]="${package}" ;;
    esac
    approved["${package}"]=1
    versions["${package}"]="${version}"
  done <<< "${rows}"

  if [[ -n "${owner:-}" && -z "${approved["${owner%%: *}"]:-}" ]]; then
    gpu_remove_error "The marker owner does not have a removable dpkg record: ${owner}"
  fi
}

# A fixture root is accepted only by this internal function, never by the CLI.
gpu_remove() (
  local dry_run="$1" root="${2:-}" keep_version="${3:-}"
  local marker="${root}/usr/lib/nvidia/alternate-install-present"
  local backup="${root}/var/lib/nvidia/log"
  local installer="${root}/usr/bin/nvidia-installer" uninstaller="${root}/usr/bin/nvidia-uninstall"
  local native_arch plan current_plan metadata mode version='' installer_version owner_status package_owners tty answer sanity_log dkms_state entry target packaged_dkms=0
  local -a targets=() apt_options=(-o quiet=0 -o APT::Get::AutomaticRemove=false -o APT::Get::Assume-Yes=false)
  local -A apt_names=() approved=() versions=()

  native_arch="$(dpkg --print-architecture)" || gpu_remove_error 'Could not determine the native package architecture'
  gpu_remove_inventory
  if [[ -e "${root}/usr/lib/nvidia/alternate-install-available" || -L "${root}/usr/lib/nvidia/alternate-install-available" ]]; then
    gpu_remove_error 'An unknown NVIDIA alternate-install handler requires manual review'
  fi

  if [[ -e "${backup}" || -L "${backup}" || -e "${uninstaller}" || -L "${uninstaller}" ]]; then
    (("${#targets[@]}" == 0)) || gpu_remove_error 'Mixed dpkg and NVIDIA runfile installations require manual review'
    [[ -f "${backup}" && ! -L "${backup}" && -f "${installer}" && ! -L "${installer}" &&
      -x "${installer}" && -x "${uninstaller}" && "${installer}" -ef "${uninstaller}" ]] ||
      gpu_remove_error 'The NVIDIA runfile record and its matching uninstaller require manual review'
    for target in "${backup}" "${installer}"; do
      metadata="$(stat -Lc '%u:%a' -- "${target}")" || gpu_remove_error "Could not inspect ${target}"
      mode="${metadata#*:}"
      [[ "${metadata%%:*}" == "${EUID}" ]] && (( (8#${mode} & 022) == 0 )) ||
        gpu_remove_error "Unexpected file ownership or permissions: ${target}"
    done
    owner_status=0
    package_owners="$(dpkg-query -S /usr/bin/nvidia-installer /usr/bin/nvidia-uninstall 2>/dev/null)" || owner_status=$?
    [[ "${owner_status}" == 1 && -z "${package_owners}" ]] || gpu_remove_error 'The NVIDIA uninstaller is package-owned or its ownership is unknown'
    read -r version < "${backup}" || gpu_remove_error 'Could not read the previous NVIDIA runfile version'
    [[ "${version}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || gpu_remove_error 'The NVIDIA runfile version requires manual review'
    installer_version="$("${installer}" --version)" || gpu_remove_error 'Could not verify the NVIDIA uninstaller version'
    [[ " ${installer_version//$'\n'/ } " == *" version ${version} "* ]] ||
      gpu_remove_error 'The NVIDIA uninstaller version differs from its installation record'
    if [[ "${version}" == "${keep_version}" ]]; then
      return 0
    fi
  fi

  if [[ -z "${version}" && ( -e "${root}/usr/bin/nvidia-smi" || -L "${root}/usr/bin/nvidia-smi" ) ]]; then
    package_owners="$(dpkg-query -S /usr/bin/nvidia-smi 2>/dev/null)" ||
      gpu_remove_error 'An unowned /usr/bin/nvidia-smi requires manual review'
    [[ -n "${approved["${package_owners%%: *}"]:-}" ]] ||
      gpu_remove_error "Unexpected owner for nvidia-smi: ${package_owners}"
  fi
  for target in "${targets[@]}"; do
    case "${target%%:*}" in nvidia-kernel-dkms|nvidia-kernel-open-dkms|nvidia-open-kernel-dkms) packaged_dkms=1 ;; esac
  done
  if command -v dkms >/dev/null 2>&1; then
    dkms_state="$(dkms status)" || gpu_remove_error 'Could not inspect NVIDIA DKMS registrations'
    while IFS= read -r entry; do
      [[ "${entry}" == nvidia/* || "${entry}" == nvidia-current/* ]] || continue
      if [[ -n "${version}" && "${entry%%[,:]*}" == "nvidia/${version}" ]] || ((packaged_dkms)); then
        continue
      fi
      gpu_remove_error "NVIDIA DKMS registration requires manual review: ${entry}"
    done <<< "${dkms_state}"
  fi

  [[ -n "${version}" || "${#targets[@]}" -gt 0 ]] || return 0
  [[ ! -d "${root}/sys/module/nvidia" ]] ||
    gpu_remove_error 'Use a maintenance boot with NVIDIA unloaded before cleanup'

  if [[ -n "${version}" ]]; then
    sanity_log="$(mktemp)" || gpu_remove_error 'Could not stage NVIDIA sanity log'
    trap 'rm -f -- "${sanity_log}"' EXIT
    "${installer}" --sanity --ui=none --log-file-name "${sanity_log}" </dev/null ||
      gpu_remove_error 'Existing NVIDIA runfile files differ from their record. Review the driver manually.'
    plan="NVIDIA runfile ${version}: uninstall its recorded driver files and DKMS registration."
  else
    plan="$(gpu_remove_apt_plan)" || exit 1
  fi

  if ((dry_run)); then
    printf '%s\n' "${plan}"
    return 0
  fi
  if ! { exec {tty}<>/dev/tty; } 2>/dev/null; then
    printf '%s\n' "${plan}" >&2
    gpu_remove_error 'Cleanup requires an interactive terminal. Run remove.sh --dry-run to review.'
  fi
  printf '%s\n' 'NVIDIA cleanup will remove:' "${plan}" >&"${tty}"
  printf '%s' 'Proceed with removal? [y/N] ' >&"${tty}"
  if ! read -r -u "${tty}" answer || [[ "${answer,,}" != y && "${answer,,}" != yes ]]; then
    gpu_remove_error 'NVIDIA cleanup cancelled'
  fi

  if [[ -n "${version}" ]]; then
    [[ "$(head -n 1 "${backup}")" == "${version}" && "${installer}" -ef "${uninstaller}" ]] ||
      gpu_remove_error 'NVIDIA installation record changed. Run cleanup again to review it.'
    "${installer}" --sanity --ui=none --log-file-name "${sanity_log}" </dev/null ||
      gpu_remove_error 'Existing NVIDIA runfile files changed during review'
    "${uninstaller}" --ui=none --no-questions --skip-module-unload <&"${tty}" ||
      gpu_remove_error 'NVIDIA runfile removal failed. Review /var/log/nvidia-uninstall.log.'
    [[ ! -e "${backup}" && ! -L "${backup}" ]] || gpu_remove_error 'NVIDIA runfile installation record remains'
    if command -v dkms >/dev/null 2>&1; then
      dkms_state="$(dkms status)" || gpu_remove_error 'Could not verify NVIDIA DKMS cleanup'
      while IFS= read -r entry; do
        [[ "${entry%%[,:]*}" != "nvidia/${version}" ]] ||
          gpu_remove_error "NVIDIA DKMS registration remains for ${version}"
      done <<< "${dkms_state}"
    fi
  else
    targets=() apt_names=() approved=() versions=()
    gpu_remove_inventory
    (("${#targets[@]}" > 0)) || gpu_remove_error 'APT targets changed. Run cleanup again to review them.'
    current_plan="$(gpu_remove_apt_plan)" || exit 1
    [[ "${current_plan}" == "${plan}" ]] ||
      gpu_remove_error 'APT removal plan changed. Run cleanup again to review it.'
    printf '%s\n' 'Confirm in APT only if its transaction matches the approved list.' >&"${tty}"
    LC_ALL=C apt-get "${apt_options[@]}" purge -- "${targets[@]}" <&"${tty}" ||
      gpu_remove_error 'APT did not complete NVIDIA cleanup'
    targets=() apt_names=() approved=() versions=()
    gpu_remove_inventory
    (("${#targets[@]}" == 0)) && [[ ! -e "${marker}" && ! -L "${marker}" ]] ||
      gpu_remove_error 'Debian NVIDIA packages or the alternate-install marker remain'
    if command -v dkms >/dev/null 2>&1; then
      dkms_state="$(dkms status)" || gpu_remove_error 'Could not verify NVIDIA DKMS cleanup'
      if grep -Eq '^nvidia(-current)?/' <<< "${dkms_state}"; then
        gpu_remove_error 'An NVIDIA DKMS registration remains after APT cleanup'
      fi
    fi
  fi
  printf '%s\n' '[setup.gpu.remove] NVIDIA cleanup complete.'
)

gpu_remove_main() {
  local dry_run=0
  local passthrough_state="${PROXMOX_GPU_STATE_ROOT:-/etc/ansible/proxmox/gpu-passthrough}"
  local passthrough_lock="${PROXMOX_GPU_LOCK_FILE:-${passthrough_state}/feature.lock}"
  case "${1:-}" in
    --dry-run) dry_run=1; shift ;;
    -h|--help) printf '%s\n' 'Usage: setup/gpu/remove.sh [--dry-run]'; return ;;
  esac
  (($# == 0)) || gpu_remove_error 'Usage: setup/gpu/remove.sh [--dry-run]'
  ((EUID == 0)) || gpu_remove_error 'Run from a root shell'

  if ((!dry_run)); then
    exec 9>/run/lock/proxmox-gpu-nvidia.lock
    flock -n 9 || gpu_remove_error 'NVIDIA setup is already running'
    mkdir -p -- "$(dirname -- "${passthrough_lock}")"
    exec 8>"${passthrough_lock}"
    flock -n 8 || gpu_remove_error 'GPU passthrough preparation is already running'
  fi
  gpu_remove "${dry_run}"
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
  gpu_remove_main "$@"
fi
