# NVIDIA driver on Proxmox VE 9

This headless installer targets amd64 Proxmox VE 9 hosts with NVIDIA Pascal,
Volta, Turing, or Ampere GPUs supported by driver 580.196.11. It uses NVIDIA's
proprietary driver with DKMS and installs `nvtop` from Debian. NVIDIA's installer
supplies `nvidia-smi` and NVML.
[NVIDIA supported products](https://download.nvidia.com/XFree86/Linux-x86_64/580.196.11/README/supportedchips.html)

## Before installing

Use a root shell during a maintenance window with a working remote or
out-of-band console. The host needs access to its PVE package repositories for
the running kernel's headers. On a UEFI system, this installer supports Secure
Boot disabled.

If an earlier driver conflicts with the runfile, host setup calls
`setup/gpu/remove.sh` before installing prerequisites. The helper lists the
planned removal and asks for confirmation on the terminal. Press Enter or
answer `n` to cancel. For a separate preview, run
`bash setup/gpu/remove.sh --dry-run` from the checkout as root.

On Debian Trixie, removing `nvidia-installer-cleanup` can also require removing
`glx-alternative-nvidia`, `glx-diversions`, and `nvidia-legacy-check`. The
helper displays the complete proposed purge. Review the APT transaction
against that list before approving it. The helper stops on unrelated removals
or unclear ownership. For a verified prior runfile installation, it uses
NVIDIA's recorded uninstaller. Use a maintenance boot with NVIDIA unloaded
for cleanup.

## Install and verify

```bash
set -o pipefail
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh | bash -s -- --host
```

Omitting `--host` also selects host installation. If Nouveau is loaded, the
script creates `/etc/modprobe.d/disable-nouveau.conf` with `blacklist nouveau`
and `options nouveau modeset=0`, then updates the current kernel's initramfs.
When it reports `reboot-required`, reboot into that kernel and rerun the same
command. If Nouveau remains loaded, check the booted kernel and initramfs for
configuration that explicitly loads the module.
[NVIDIA Nouveau instructions](https://download.nvidia.com/XFree86/Linux-x86_64/580.196.11/README/commonproblems.html#interactionwiththenouveaudriver)

Once the script reports that NVIDIA was installed, reboot manually and run
`nvidia-smi` and `nvtop` on the Proxmox host. Use any supported GPU for hardware
acceptance. Record the generation tested and confirm that both tools show the
same GPU. A rerun with a healthy driver installs `nvtop` if needed and skips the
driver build. For an installation error, check `/var/log/nvidia-installer.log`.

## Optional VFIO preparation

Review the complete NVIDIA GPU inventory and the existing passthrough runbook
before preparing all NVIDIA GPUs for VFIO. This action gives those GPUs to
VFIO on the next boot and can remove host console output.
[Proxmox GPU passthrough runbook](https://github.com/devs-guide/proxmox/blob/main/docs/setup/vm/gpu/pve-9.1.md#7-optional-blacklist-fallback)

```bash
set -o pipefail
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh |
  bash -s -- --host --blacklist --yes --allow-host-display-loss
```

Reboot manually after preparation. VM attachment and restoring host ownership
use the existing VM GPU workflow.
