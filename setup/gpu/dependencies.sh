#!/usr/bin/env bash
# NVIDIA build/monitoring prerequisites. Safe to source from the NVIDIA runner.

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


NV_DEPENDENCY_PLAN='{}'
NV_DEPENDENCY_CHANGED=0
NV_DEPENDENCY_MISSING=()

dependencies.prepare() {
  local mode="${1:-build}" header package status version candidate_version items='[]'
  local -a requested=(nvtop)
  NV_DEPENDENCY_MISSING=()
  if [[ "${mode}" == build ]]; then
    if [[ "${TARGET}" == host ]]; then header="proxmox-headers-${KERNEL}"; else header="linux-headers-${KERNEL}"; fi
    requested+=(ca-certificates curl jq kmod build-essential dkms pkg-config libglvnd-dev "${header}")
    [[ ! -d "${SYSFS_ROOT}/firmware/efi" ]] || requested+=(mokutil)
  fi
  for package in "${requested[@]}"; do
    status="$(dpkg-query -W -f='${db:Status-Status}' "${package}" 2>/dev/null || true)"
    version="$(dpkg-query -W -f='${Version}' "${package}" 2>/dev/null || true)"
    candidate_version="${version}"
    if [[ "${status}" != installed ]]; then
      candidate_version="$(candidate "${package}")"
      NV_DEPENDENCY_MISSING+=("${package}")
    fi
    items="$(jq -cn --argjson items "${items}" --arg name "${package}" --arg status "${status}" --arg version "${version}" --arg candidate "${candidate_version}" \
      '$items + [{name:$name,installed:($status=="installed"),installed_version:(if $status=="installed" then $version else null end),candidate:$candidate,action:(if $status=="installed" then "none" else "install" end)}]')"
  done
  NV_DEPENDENCY_PLAN="$(jq -cn --arg kernel "${KERNEL}" --arg mode "${mode}" --arg observed_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson packages "${items}" \
    '{schema_version:1,vendor:"nvidia",kernel:$kernel,mode:$mode,observed_at:$observed_at,packages:$packages,would_change:($packages|any(.action=="install"))}')"
  ((${#NV_DEPENDENCY_MISSING[@]} == 0)) || simulate "${NV_DEPENDENCY_MISSING[@]}"
}

dependencies.verify() {
  local mode="${1:-build}" package
  while IFS= read -r package; do
    [[ "$(dpkg-query -W -f='${db:Status-Status}' "${package}" 2>/dev/null)" == installed ]] || die "APT completed but ${package} is not installed"
  done < <(jq -r '.packages[].name' <<< "${NV_DEPENDENCY_PLAN}")
  if [[ "${mode}" == build ]]; then
    command -v dkms >/dev/null 2>&1 || die 'APT completed but the dkms executable is still missing'
    [[ -r "${ROOT_PREFIX}/lib/modules/${KERNEL}/build/Makefile" ]] || die "Missing usable headers for running kernel ${KERNEL}"
  fi
  need nvtop
}

dependencies.result() {
  local state="$1" error="${2:-}" value
  value="$(jq -cn --arg state "${state}" --arg error "${error}" --arg stage "${STAGE}" --arg kernel "${KERNEL}" --argjson changed "${NV_DEPENDENCY_CHANGED}" \
    '{schema_version:1,vendor:"nvidia",state:$state,stage:$stage,kernel:$kernel,changed:($changed==1),error:(if $error=="" then null else $error end)}')"
  nvidia.atomic_json "${value}" "${ROOT_PREFIX}/var/lib/proxmox-gpu/dependencies.result.json"
}

dependencies.install() {
  local mode="${1:-build}"
  dependencies.prepare "${mode}"
  if ((DRY_RUN == 1)); then return; fi
  STAGE=prerequisites
  nvidia.atomic_json "${NV_DEPENDENCY_PLAN}" "${ROOT_PREFIX}/var/lib/proxmox-gpu/dependencies.plan.json"
  if ((${#NV_DEPENDENCY_MISSING[@]} > 0)); then
    log "Installing NVIDIA prerequisites: ${NV_DEPENDENCY_MISSING[*]}"
    NV_DEPENDENCY_CHANGED=1
    packages.install "${NV_DEPENDENCY_MISSING[@]}"
  fi
  dependencies.verify "${mode}"
  dependencies.result ready
}

if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]:-}" == "$0" ]]; then
  set -euo pipefail
FEATURE_SUPPORT_FILES=(
  "setup/gpu/bootstrap.sh"
  "setup/gpu/inventory.sh"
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
  nvidia.entry dependencies "${NVIDIA_ENTRY_SOURCE}" "$@"
fi
