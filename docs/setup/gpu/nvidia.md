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

Installs systemwide `nvtop`, `nvidia-smi`, and matching NVML libraries. Native
setup adds matching running-kernel headers, Debian's regular NVIDIA DKMS driver,
driver utilities, and CUDA runtime libraries. It does not install the CUDA
development toolkit or change driver repositories. Only configured Debian
driver sources are accepted; APT plans proposing removals are refused.

Debian's detector must recommend the regular `nvidia-driver` for each PCI ID.
Unsupported/legacy/Tesla branches require separate review. Monitoring packages
may already be installed when compatibility detection fails. Missing headers,
foreign .run installations, unresolved blacklists, or driver overrides stop
native setup. Enabled/unknown Secure Boot is refused: v1 does not enroll keys
or disable Secure Boot. A failed DKMS/APT operation may leave partial package
changes and never reports native readiness.

Dry-run performs discovery and APT simulation, not a driver build. Reboot
manually when requested, then rerun setup and `--check`. No action unloads a
live graphics module, live-unbinds VFIO devices, or reboots. Native readiness
requires installed packages, DKMS for the running kernel, NVIDIA ownership,
matching module/driver versions, and NVML visibility of every NVIDIA GPU.
Successful setup records `/var/lib/proxmox-gpu-nvidia/result.json`; read-only
checks always inspect live state and return nonzero when it is not native-ready.

For tools without kernel drivers, append `--tools-only`. Existing VFIO
ownership makes the bare command preserve all GPU bindings and install tools
only. APT recommends are disabled and tools-only plans adding kernel modules
or kernel/header packages are refused. `nvtop` also supports AMD/Intel GPUs;
host tools cannot monitor an NVIDIA GPU assigned fully to a VM.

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
