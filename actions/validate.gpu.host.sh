#!/usr/bin/env bash
set -euo pipefail
if [[ "${GITHUB_ACTIONS:-}" != true || "$(uname -s)" != Linux ]]; then
  printf '[validate.gpu.host][error] Run only in pinned Linux GitHub Actions\n' >&2
  exit 1
fi
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for name in inventory dependencies intel amd bootstrap; do
  bash -n "${ROOT}/setup/gpu/${name}.sh"
done
bash -n "${ROOT}/cli/gpu/discovery.sh"
python3 "${ROOT}/tests/unit/gpu_host_test.py"
printf '[validate.gpu.host][ok] Shared host inventory/dependency contracts passed\n'
