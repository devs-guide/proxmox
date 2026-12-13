# NVIDIA inventory and prerequisites

These entrypoints support NVIDIA driver installation and nvtop monitoring on a
native Proxmox VE 9 / Debian 13 amd64 host. Pascal through Ampere is the current
acceptance range; no particular GPU model or PCI address is a default.

## Commands

Run from a root shell on the Proxmox host:

```bash
# Install missing prerequisites, the official NVIDIA driver, and nvtop.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh | bash

# Collect NVIDIA facts and save /var/lib/proxmox-gpu/inventory.json.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/inventory.sh | bash

# Collect facts without saving them.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/inventory.sh | bash -s -- --stdout

# Preview NVIDIA build/monitoring prerequisites without changes.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/dependencies.sh | bash -s -- --dry-run

# Install prerequisites only; this does not install or load a GPU driver.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/dependencies.sh | bash
```

`inventory.sh` also accepts `--output PATH`. Its schema-1 JSON records the
platform and running kernel, NVIDIA PCI identities and bindings, visible NVIDIA
device nodes, package versions, and the loaded NVIDIA module version. Collection
does not require a working GPU driver and succeeds with an empty device list.
Only NVIDIA devices are collected; VM configuration is not parsed.

`dependencies.sh --check` verifies prerequisites without installing packages or
saving state. `--dry-run` uses existing APT metadata to describe and simulate
missing packages. Both return a clear failure when prerequisites or matching
package candidates are unavailable. Inventory never installs packages.

Mutating setup can bootstrap missing jq/curl after platform validation and APT
simulation. Native setup requires DKMS, compiler tools, headers matching the
running PVE kernel, nvtop, and supporting runtime/helper packages. Installation
verifies package status, the DKMS executable, and usable headers before any
NVIDIA driver build. No Python framework or compute toolkit is required.

## Results and monitoring

Inventory is saved atomically at `/var/lib/proxmox-gpu/inventory.json` for later
Ansible collection. Dependency planning and outcomes are recorded beside it as
`dependencies.plan.json` and `dependencies.result.json`. Saved JSON is evidence;
it is never executable provisioning input. Read-only modes do not save facts.
The existing `/var/lib/proxmox-gpu-nvidia/result.json` and driver logs remain.

The NVIDIA script retains its reviewed official R580 installer, hardware metadata
and module-flavor selection, package reconciliation, and compile-before-Nouveau-
suppression behavior. If a manual reboot is requested, reboot and rerun the same
published NVIDIA command. Then verify monitoring with:

```bash
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh | bash -s -- --check
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh | bash -s -- --monitor
```

`--monitor` requires a controlling terminal. `--tools-only` installs nvtop alone
and does not establish driver/NVML readiness. Default setup preserves VFIO
ownership and existing ownership guards; it never unbinds a live GPU or reboots.

## Scope and validation

All active implementation helpers and catalogs remain under `setup/gpu/`.
Intel/AMD setup, firmware repair, CUDA/ROCm profiles, and PCI assignment parser
changes are outside this feature. The complete broader implementation is
preserved on [feature/gpu-vendors-deferred](https://github.com/devs-guide/proxmox/tree/feature/gpu-vendors-deferred).

Automated validation runs only in pinned Linux GitHub Actions. Never run the
validators or fixtures on local macOS. CI covers the actual production scripts,
missing DKMS, failed/incomplete installation, matching headers, APT failures,
read-only behavior, streamed entrypoints, driver checks, and reboot/resume.
Human acceptance uses the published script on supported hardware and confirms
nvtop displays the eligible GPU. CI does not certify a real GPU/kernel build.
