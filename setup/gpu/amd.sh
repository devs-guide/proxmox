#!/usr/bin/env bash
# Native Proxmox GPU amd entrypoint.
set -euo pipefail
FEATURE_SUPPORT_FILES=(
  "setup/gpu/bootstrap.sh"
  "cli/gpu/host.py"
  "cli/gpu/discovery.sh"
  "setup/gpu/profiles.catalog.json"
  "setup/gpu/nvidia.supported-gpus.json"
  "setup/gpu.amd.sh"
 )
GPU_ENTRY_SOURCE="${BASH_SOURCE[0]:-}"
GPU_PAGES_BASE_URL="${PROXMOX_GPU_PAGES_BASE_URL:-https://devs-guide.github.io/proxmox}"
GPU_BOOTSTRAP_TMP="$(mktemp -d "${TMPDIR:-/tmp}/proxmox-gpu.XXXXXX")"
trap 'rm -rf -- "${GPU_BOOTSTRAP_TMP}"' EXIT
if [[ -f "${GPU_ENTRY_SOURCE}" && -s "$(dirname "${GPU_ENTRY_SOURCE}")/bootstrap.sh" ]]; then
  source "$(dirname "${GPU_ENTRY_SOURCE}")/bootstrap.sh"
else
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "${GPU_PAGES_BASE_URL}/setup/gpu/bootstrap.sh" -o "${GPU_BOOTSTRAP_TMP}/bootstrap.sh"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "${GPU_BOOTSTRAP_TMP}/bootstrap.sh" "${GPU_PAGES_BASE_URL}/setup/gpu/bootstrap.sh"
  else
    printf '[setup.gpu][error] curl or wget is required\n' >&2; exit 1
  fi
  source "${GPU_BOOTSTRAP_TMP}/bootstrap.sh"
fi
gpu.bootstrap.main native --vendor amd "$@"
