#!/usr/bin/env bash
# Shared bootstrap for streamed native GPU entrypoints. No GPU/JSON dependency.

gpu.bootstrap.fetch() {
  local relative="$1" destination="$2"
  mkdir -p "$(dirname "${destination}")"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "${GPU_PAGES_BASE_URL}/${relative}" -o "${destination}"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "${destination}" "${GPU_PAGES_BASE_URL}/${relative}"
  else
    printf '[setup.gpu][error] curl or wget is required\n' >&2; return 1
  fi
  [[ -s "${destination}" ]]
}

gpu.bootstrap.tools() {
  local readonly="$1" root="${PROXMOX_GPU_ROOT:-${PROXMOX_NVIDIA_ROOT:-}}" policy plan package
  local -a missing=()
  for package in python3 jq curl; do
    command -v "${package}" >/dev/null 2>&1 || missing+=("${package}")
  done
  ((${#missing[@]} > 0)) || return 0
  [[ "${readonly}" == 0 ]] || {
    printf '[setup.gpu][error] Missing bootstrap tools: %s; run default setup to install them\n' "${missing[*]}" >&2
    return 1
  }
  # Verify the basic host boundary before bootstrapping any package.
  [[ "$(id -u)" == 0 && "$(dpkg --print-architecture)" == amd64 && "$(uname -r)" == *-pve ]] || return 1
  [[ "$(pveversion)" == pve-manager/9.* ]] || return 1
  [[ -r "${root}/etc/os-release" ]] || return 1
  policy="$(. "${root}/etc/os-release"; printf '%s:%s' "${ID:-}" "${VERSION_CODENAME:-}")"
  [[ "${policy}" == debian:trixie ]] || return 1
  for package in --container --vm; do
    policy="$(systemd-detect-virt "${package}" || true)"
    [[ "${policy}" == none ]] || return 1
  done
  # Use the same lock descriptors inherited by the Python dependency manager.
  if [[ -z "${PROXMOX_GPU_LOCK_FD:-}" ]]; then
    mkdir -p "${root}/run/lock" "${root}/etc/ansible/proxmox/gpu-passthrough"
    exec 7>"${root}/run/lock/proxmox-gpu.lock"
    flock -n 7 || return 1
    exec 9>"${root}/etc/ansible/proxmox/gpu-passthrough/feature.lock"
    flock -n 9 || return 1
    export PROXMOX_GPU_LOCK_FD=7
  fi
  printf '[setup.gpu] Installing bootstrap tools: %s\n' "${missing[*]}" >&2
  plan="$(apt-get -s --no-install-recommends install "${missing[@]}")" || return 1
  if awk '$1 == "Remv" || $1 == "Purg" {bad=1}
    $1 == "Inst" && ($2 ~ /^(nvidia-|libnvidia-|libcuda|cuda-drivers|amdgpu-dkms|linux-image-|proxmox-kernel-)/) {bad=1}
    END {exit !bad}' <<< "${plan}"; then
    printf '[setup.gpu][error] Bootstrap APT plan proposes removals or driver/kernel changes\n' >&2; return 1
  fi
  DEBIAN_FRONTEND=noninteractive apt-get -y --no-install-recommends install "${missing[@]}" >&2 || return 1
  for package in "${missing[@]}"; do
    command -v "${package}" >/dev/null 2>&1 || return 1
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "${package}")" == installed ]] || return 1
  done
}

gpu.bootstrap.main() {
  local action="$1" readonly=0 local_root="" relative
  shift
  if [[ -f "${GPU_ENTRY_SOURCE}" ]]; then
    local_root="$(cd "$(dirname "${GPU_ENTRY_SOURCE}")/../.." && pwd)"
  fi
  if [[ -n "${local_root}" && -s "${local_root}/cli/gpu/host.py" ]]; then
    GPU_SUPPORT_ROOT="${local_root}"
    for relative in "${FEATURE_SUPPORT_FILES[@]}"; do
      [[ -s "${GPU_SUPPORT_ROOT}/${relative}" ]] || {
        printf '[setup.gpu][error] Missing declared dependency: %s\n' "${relative}" >&2; return 1
      }
    done
  else
    GPU_SUPPORT_ROOT="${GPU_BOOTSTRAP_TMP}/support"
    for relative in "${FEATURE_SUPPORT_FILES[@]}"; do
      gpu.bootstrap.fetch "${relative}" "${GPU_SUPPORT_ROOT}/${relative}" || return 1
    done
  fi
  [[ "${action}" != inventory ]] || readonly=1
  for relative in "$@"; do
    case "${relative}" in --dry-run|--check|--monitor|-h|--help) readonly=1 ;; esac
  done
  gpu.bootstrap.tools "${readonly}" || return 1
  python3 "${GPU_SUPPORT_ROOT}/cli/gpu/host.py" "${action}" "$@"
}
