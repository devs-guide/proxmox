# NVIDIA driver on Proxmox VE 9

This headless installer targets amd64 Proxmox VE 9 hosts with Pascal or Ampere
GPUs. It installs NVIDIA's proprietary driver 580.196.11 and registers the
kernel module with DKMS. It provides `nvidia-smi` for checking GPU access.

## Before installing

Use a root shell during a maintenance window. The host needs access to its PVE
package repositories for the running kernel's headers. On a UEFI system, this
installer supports Secure Boot disabled.

If the host has Debian NVIDIA packages left from a previous installation,
remove those packages through interactive APT first. For a host with only
`libnvidia-ml1:amd64`, `nvidia-alternative`, and `nvidia-smi` remaining, run
`apt purge libnvidia-ml1:amd64 nvidia-alternative nvidia-smi`. Cancel if APT
proposes removing unrelated packages.

If Nouveau is loaded, create `/etc/modprobe.d/disable-nouveau.conf` with these
two lines, run `update-initramfs -u -k "$(uname -r)"`, then reboot manually.
[NVIDIA's Nouveau instructions](https://download.nvidia.com/XFree86/Linux-x86_64/580.196.11/README/commonproblems.html)
explain the console and initramfs requirements.

```text
blacklist nouveau
options nouveau modeset=0
```

## Install and verify

```bash
set -o pipefail
wget -qO- https://devs-guide.github.io/proxmox/setup/gpu/nvidia.sh | bash
```

Reboot manually after installation, then run `nvidia-smi`. Confirm that the
expected GPUs and driver version appear. Running the same install command
again skips installation when the pinned proprietary driver is loaded and
`nvidia-smi` lists the GPUs. For an installation error, check
`/var/log/nvidia-installer.log`.
