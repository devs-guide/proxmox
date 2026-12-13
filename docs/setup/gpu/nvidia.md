# NVIDIA monitoring and Docker VM passthrough

Optional, unreleased feature for amd64 PVE 9/Trixie hosts and explicit Debian
13 QEMU/KVM guests. Hardware acceptance is pending. Fixture success does not
certify a particular GPU/kernel/driver combination.

## Native host setup

Run as root:

```bash
set -o pipefail
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh |
  bash -s -- --dry-run
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh | bash
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh |
  bash -s -- --check
```

Default setup installs **NVIDIA's official driver with DKMS**, plus `nvtop`.
The reviewed catalog currently pins R580.196.11 and its SHA-256 checksum. It
uses the official no-compat32 `.run` archive, not Debian's 550 driver or
packages intended for another Debian release. APT supplies `nvtop`, matching
running-kernel headers, DKMS, and compiler prerequisites. No CUDA development
toolkit or Docker installation is needed for host monitoring.

### Hardware selection

Pascal is the minimum supported architecture, not an expected GPU model.
Every NVIDIA display/compute PCI function is discovered live. The runner
matches PCI and subsystem identities against the unmodified `supported-gpus`
metadata included in the verified NVIDIA archive. Marketing names and PCI
addresses never decide eligibility. The same release may also support older
hardware listed by NVIDIA; legacy branches and unknown identities are refused.

NVIDIA's `kernelopen` and `gsp_proprietary_supported` feature flags determine
the common module flavor. Pascal/Volta require proprietary modules. Compatible
mixed inventories use proprietary modules when necessary; newer-only
inventories prefer NVIDIA's open modules. Blackwell requires open modules.
The userspace NVIDIA driver and NVML remain NVIDIA's official components in
both cases. An inventory requiring both mutually exclusive flavors is reported
before driver changes. No device is silently disabled to make a plan fit.

Devices already assigned through VFIO are reported as `assigned-elsewhere` and
excluded from host monitoring. Other host devices can be installed/checked
without changing those assignments, provided existing persistent passthrough
policy does not conflict. A fully VFIO-owned inventory installs only `nvtop`.
The runner does not change VFIO configuration, boot-kernel selection, or VM
attachments.

### Installation and reboot stages

1. `--dry-run` reports inventory, selected release/flavor, exact conflicting
   NVIDIA packages, required headers, and boot stages. It performs APT
   simulation, not a driver build, and writes no persistent state.
2. Default setup installs missing prerequisites, including DKMS and the matching
   running-kernel headers. It verifies that both the DKMS package and executable
   are available before continuing. It then verifies the archive checksum and
   compiles the modules in private temporary storage against the running
   kernel. A build failure leaves Nouveau configuration unchanged.
3. If Nouveau is loaded, setup writes its own Nouveau suppression file,
   updates the current kernel's initramfs, and reports `reboot-required`.
   **Reboot manually, then rerun the same default command.** No driver is
   unloaded automatically and no unattended post-reboot service is installed.
4. Once Nouveau is inactive, setup revalidates and purges only enumerated
   conflicting NVIDIA packages, installs the official driver with DKMS,
   updates the current kernel's initramfs, and checks live monitoring.

Reconciliation refuses any unrelated package removals and never runs a broad
purge, autoremove, distribution upgrade, or repository trust-policy change.
Missing DKMS on a fresh host is installed automatically by default setup; do
not install it separately or use `--tools-only` to repair the driver. Package
lookup and installation phases print progress, and unsuccessful exits include
the stage and exit status even before persistent installation logs exist.
Removing exact conflicting driver packages also removes their stale Debian
module aliases. A missing header candidate, unsupported kernel build,
unmanaged `.run` installation, foreign configuration, or unresolved NVIDIA
blacklist stops setup. Enabled/unknown Secure Boot remains refused; this
runner does not enroll signing keys or disable Secure Boot.

A loaded NVIDIA driver is never replaced while it is running. If a selected
stack is already healthy, setup only ensures `nvtop` is installed. If an
existing loaded stack differs or is unhealthy, arrange a maintenance boot
with NVIDIA unloaded before replacement. This prevents unexpected unloading
or userspace replacement underneath active GPU workloads.

`--tools-only` now installs only `nvtop`. It deliberately does not install,
replace, or downgrade NVIDIA userspace libraries, including a managed vendor
stack. Tools installation is not GPU readiness. Rerun default setup to install
the driver needed for NVML monitoring.

### Live checks and interactive monitoring

After setup finishes:

```bash
set -o pipefail
GPU_SCRIPT=https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh
wget -qO- "$GPU_SCRIPT" | bash -s -- --check
wget -qO- "$GPU_SCRIPT" | bash -s -- --monitor
```

`--check` validates the running kernel's exact DKMS installation, loaded and
on-disk module versions, module flavor, NVIDIA device nodes, and NVML visibility
of every compatible host-owned GPU. Available telemetry may be `N/A` when a
GPU does not implement a metric. No specific GPU model is required.

`--monitor` performs the same checks and starts `nvtop` through `/dev/tty` so
streaming the script does not steal the application's terminal input. Run it
in an interactive terminal; a noninteractive session receives a clear error.
Checks and monitoring do not rewrite saved results.

Schema-2 `/var/lib/proxmox-gpu-nvidia/result.json` records the installer revision,
observation time, actual kernel, selected source/release/flavor, current stage,
and individual device statuses. Schema-1 results are historical evidence only;
no saved result establishes current readiness. Mutating attempts keep logs,
the original package inventory, exact removal list, and boot configuration
backups under private `run.*` directories in the same directory. A failed
installation may leave partial package changes and is recorded as failed;
never interpret it as a successful rollback or monitoring acceptance.

The release catalog and vendor metadata are declared runner dependencies,
published and validated with the same feature revision. To refresh a catalog,
verify the official archive's SHA-256, extract its `supported-gpus` JSON
unchanged, update the catalog checksum/release URL, and exercise the production
runner's compatibility fixtures. Catalog entries are ordered newest reviewed
first; selection requires one common flavor across the complete host inventory.
Do not replace this with an unbounded `latest` download.

### Human acceptance

Use only the published commands above: dry-run, setup, manual reboot/rerun if
requested, check, and monitor. Confirm live GPUs appear in `nvtop`, metrics
refresh where supported, monitoring survives another reboot, and setup reruns
without replacing a healthy driver. Record the actual hardware/kernel/release
combination. One server's success does not certify every GPU or kernel.

## Full passthrough to a Docker VM

Review the complete NVIDIA inventory, stop host GPU workloads, and keep tested
out-of-band access. Global NVIDIA blacklisting delegates to the existing VFIO
transaction workflow:

```bash
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh |
  bash -s -- --blacklist --allow-host-display-loss --dry-run
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh |
  bash -s -- --blacklist --allow-host-display-loss --yes
```

Prepares every NVIDIA slot and its associated functions for exact-BDF early
VFIO binding and blacklists NVIDIA/Nouveau host drivers. It does not attach
GPUs or alter VM configuration. Reboot, then follow the existing
[PVE 9 runbook](../vm/gpu/pve-9.1.md) to verify and attach the selected slot to
your stopped Docker VM using `--profile linux-compute`. For partial NVIDIA
selection, use that runner's BDF selectors; it avoids a global vendor blacklist.

Inside the Debian 13 VM:

```bash
set -o pipefail
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh |
  bash -s -- --target guest
# Reboot the guest and rerun native setup if requested, then:
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh |
  bash -s -- --target guest --docker --restart-docker
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh |
  bash -s -- --target guest --docker --check
```

Docker must already be installed and rootful. The opt-in adds NVIDIA's signed
stable Container Toolkit repository, installs the toolkit, and renders Docker
configuration using `nvidia-ctk`, preserving unrelated settings. It backs up the
old daemon configuration and restarts Docker only when configuration changes,
with explicit `--restart-docker` approval. Restart failure restores the previous
configuration and attempts service recovery. Docker setup is deferred while
native setup requires a reboot. Rootless Docker and Docker installation are
outside v1. Monitor the assigned GPU with `nvtop` and `nvidia-smi` in the VM.
Verify actual container GPU access with an approved GPU-enabled image; runtime
registration alone is not workload acceptance.

## Recovery and hardware acceptance

Detach all VM GPU attachments first. Append `--unblacklist --yes` or
`--restore-native --yes` to the streamed command to delegate restoration of an
NVIDIA-only schema-v4 managed host preparation. Both restore the complete
managed preparation, not only blacklist lines. Reboot, then run default setup
for native installation/verification. Mixed-vendor, foreign, legacy, attached,
or drifted state requires the full VM GPU workflow; no foreign file is deleted.
Its existing backup, checksum, bootloader, and rollback checks remain authoritative.

Before marking hardware accepted, record PCI IDs, PVE/kernel/driver versions,
native checks, ordinary-user monitoring, and actual `nvtop` visibility. Require
every assigned PCI function to use VFIO on the host, guest/container GPU
visibility, three VM shutdown/start cycles, and successful detach/unprepare
plus native recovery after reboot. No official release is created by publishing
this feature to the guarded Pages test channel.

## Later sprint

`setup/gpu/blacklist.sh`, `setup/gpu/amd.sh`, and broader GPU feature extraction
are reserved for another sprint. They are not created or published here.
Existing AMD files and URLs stay in place. The NVIDIA feature uses the
structured URL above, with no flat alias.

NVIDIA discovery and prerequisites are shared with the [inventory and dependency entrypoints](https://devs-guide.github.io/proxmox/docs/setup/gpu/shared.md), all implemented under `setup/gpu/`. Default setup installs missing DKMS before building the driver.
