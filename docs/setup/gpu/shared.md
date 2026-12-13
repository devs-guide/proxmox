# Host GPU inventory and dependencies

These entrypoints prepare monitoring on a direct Proxmox VE 9 / Debian 13
amd64 host. They discover hardware rather than assuming a model or PCI address.
The NVIDIA baseline covers Pascal and newer devices present in its reviewed
driver metadata. Unknown hardware remains visible in inventory.

## Published commands

Run from a root shell on the Proxmox host:

```bash
# Save facts and print the same JSON.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/inventory.sh | bash

# Inventory without saving anything (also suitable for Ansible collection).
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/inventory.sh | bash -s -- --stdout

# Preview prerequisites for every eligible detected GPU.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/dependencies.sh | bash -s -- --dry-run

# Install prerequisites; this command does not install a vendor driver.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/dependencies.sh | bash

# Prepare the desired vendor's driver and monitoring.
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh | bash
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/intel.sh | bash
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/amd.sh | bash
```

`inventory.sh` accepts `--output PATH` instead of the standard save location.
`dependencies.sh` accepts `--vendor all|nvidia|intel|amd` and
`--profile monitor|cuda|rocm`; the defaults are `all` and `monitor`.
Vendor entrypoints select their vendor. `--check` verifies without changes;
`--dry-run` inspects and simulates using configured APT metadata without
installing packages or saving facts. Intel/AMD `--monitor` checks readiness
and opens nvtop on the controlling terminal. NVIDIA's existing `--monitor`,
`--tools-only`, guest, Docker, and explicit ownership options remain available.

Missing Python 3, jq, and curl can be installed during default setup after a
host boundary and APT simulation check. Inventory and read-only modes report
missing tools instead. Install prerequisites first if the host lacks these tools.
APT lists must be usable; a missing candidate is reported explicitly. The
feature does not substitute another Debian release's repositories.

## Saved facts

The shared state directory is `/var/lib/proxmox-gpu/`:

| File | Meaning |
| --- | --- |
| `inventory.json` | Schema 1, observation time, host/platform/kernel, sorted PCI devices, driver bindings, assignment evidence, device nodes, software versions, and independent driver/monitoring/compute observations. |
| `dependencies.plan.json` | Selected vendor/profile/devices and packages, installed/candidate versions, reasons, and proposed actions. |
| `dependencies.result.json` | Dependency installation/check outcome, stage, change status, and failure message. |
| `result.json` | Vendor setup outcome, including NVIDIA reboot requirements and failures. |

JSON writes use atomic replacement. New observations replace stale snapshots;
setup never executes instructions from saved JSON. Ansible can collect facts
with `slurp` or call the read-only inventory command and parse stdout as JSON.
No Ansible provisioning is introduced by this feature. NVIDIA also preserves
its existing `/var/lib/proxmox-gpu-nvidia/` results and installation evidence.

Architecture is nullable. NVIDIA compute capability can identify its generation
after the driver works; AMD KFD topology can identify a native `gfx` target.
Unavailable authoritative probes remain unknown rather than guessing from the
marketing name. Native monitoring does not depend on architecture enrichment.

## Dependencies and compatibility

Monitoring installs nvtop and its required runtime/discovery dependencies.
The official NVIDIA driver path additionally installs DKMS, compiler tools,
and headers matching the running PVE kernel before compilation. Native
Intel (`i915`/`xe`) and AMD (`amdgpu`) paths use the kernel's modules and PVE
firmware; they do not require DKMS or a compute toolkit merely to run nvtop.
Intel module selection follows the kernel's PCI alias and never enables
force-probe. Existing AMD firmware repair retains targeted blob provenance.

CUDA and ROCm are explicit compute requests and include monitoring prerequisites.
Compatibility requires a reviewed catalog entry for the GPU architecture, OS,
running kernel, and working driver. The initial catalog contains **no accepted
native PVE compute installation combinations**. Requests therefore return a
clear unsupported result before package changes. In particular, Pascal/Volta
cannot be assigned CUDA 13. Future reviewed entries pin exact userspace package
versions available in configured repositories, preserve the host driver, and
remain independent of monitor support. The catalog is checked into the same
published dependency graph as the implementation.

All setup/dependency mutations share a lock and respect the passthrough lock.
The new monitoring entrypoints preserve VFIO binding, VM assignments, and
module suppression. Their inventory records excluded GPUs. The legacy
`setup.gpu.amd.sh` URL retains its explicit historical takeover behavior; use
the structured AMD URL above for monitoring without takeover.

NVIDIA still verifies a build before preparing Nouveau suppression, requests a
manual reboot, and resumes when the same published script is rerun. No script
reboots automatically or unbinds a live device. A missing live interface is a
readiness failure, not proof that rebooting will fix it. Successful interface
checks should be followed by interactive nvtop verification: available metrics
depend on hardware and driver support.

## Acceptance

Automation runs only in pinned Linux GitHub Actions. Local macOS validation and
fixtures are prohibited. CI checks production parsers, mixed and unknown
hardware, missing DKMS, package failures/conflicts, native Intel/AMD profiles,
read-only modes, locking, idempotence, streamed dependencies, and publication.

Human acceptance uses the published entrypoints on eligible supported hardware:
compare saved facts to live PCI bindings, inspect the package plan, install the
selected vendor, follow any manual reboot instruction, rerun `--check`, and
open nvtop. No particular GPU model is an acceptance requirement. Real hardware
and reboot acceptance are recorded separately from fixture results.
