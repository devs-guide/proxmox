#!/usr/bin/env bash
set -euo pipefail
if [[ "${GITHUB_ACTIONS:-}" != true || "$(uname -s)" != Linux ]]; then
  printf '[validate.gpu.nvidia][error] Run only in the pinned Linux GitHub Actions workflow\n' >&2
  exit 1
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bash -n "${ROOT}/setup/gpu/nvidia.sh"
bash -n "${ROOT}/setup/gpu/nvidia.native.sh"
bash -n "${ROOT}/setup/gpu/bootstrap.sh"
bash -n "${ROOT}/setup/gpu/inventory.sh"
bash -n "${ROOT}/setup/gpu/dependencies.sh"
grep -Fqx 'setup/gpu/nvidia.sh|setup/gpu/nvidia.sh|feature' "${ROOT}/actions/pages.features.txt"
grep -Fqx 'docs/setup/gpu/nvidia.md|docs/setup/gpu/nvidia.md|plain' "${ROOT}/actions/pages.features.txt"
[[ ! -e "${ROOT}/setup/gpu/blacklist.sh" && ! -e "${ROOT}/setup/gpu/amd.sh" ]]
[[ -s "${ROOT}/setup/gpu.amd.sh" ]]
python3 "${ROOT}/tests/unit/gpu_nvidia_test.py"
python3 "${ROOT}/tests/unit/gpu_nvidia_helpers_test.py"
printf '[validate.gpu.nvidia][ok] NVIDIA runner and structured publication contracts passed\n'
