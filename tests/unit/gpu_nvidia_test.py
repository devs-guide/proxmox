#!/usr/bin/env python3
"""Execute the production NVIDIA runner against isolated command/sysfs fixtures."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / "setup/gpu/nvidia.sh"
STUB = r'''#!/usr/bin/env python3
import json, os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
root = pathlib.Path(os.environ['PROXMOX_NVIDIA_ROOT'])
with (root/'commands').open('a') as f: f.write(json.dumps([name]+args)+'\n')
def env(key, default=''): return os.environ.get('FAKE_'+key, default)
def out(value): print(value)
if name == 'id': out('0')
elif name == 'dpkg': out(env('ARCH', 'amd64'))
elif name == 'uname': out(env('KERNEL', '6.14.11-4-pve'))
elif name == 'pveversion': out(env('PVE', 'pve-manager/9.2.2/test'))
elif name == 'systemd-detect-virt':
    out(env('CONTAINER', 'none') if '--container' in args else env('VM', 'none'))
elif name == 'dpkg-query':
    if env('PACKAGE_MISSING') == args[-1]: sys.exit(1)
    out('installed' if 'Status' in args[1] else '550.163.01-2')
elif name == 'apt-cache':
    if args == ['policy']:
        out('500 https://deb.example/debian trixie/non-free amd64 Packages\n release o=Debian,a=stable,n=trixie')
    elif args[0] == 'madison': out(args[1]+' | 550.163.01-2 | '+env('ORIGIN', 'https://deb.example/debian')+' trixie/non-free amd64 Packages')
    else: out('  Candidate: '+ ('(none)' if env('MISSING_CANDIDATE') in (args[1], 'all') else '550.163.01-2'))
elif name == 'apt-get':
    if '-s' in args:
        out(env('APT_PLAN', 'Inst nvtop (3.2.0-1 Debian:13/stable [amd64])'))
    elif env('APT_FAIL'): sys.exit(12)
elif name == 'modprobe':
    if '--showconfig' in args: out(env('MODCONFIG'))
    elif env('MODPROBE_FAIL'): sys.exit(1)
elif name == 'modinfo':
    if env('MODINFO_FAIL'): sys.exit(1)
    if env('DEBIAN_LAYOUT') and args[-1]=='nvidia': sys.exit(1)
    out(env('MODULE_VERSION', '550.163.01') if '-F' in args else 'filename: nvidia.ko')
elif name == 'dkms':
    out(('nvidia-current' if env('DEBIAN_LAYOUT') else 'nvidia')+'/550.163.01, '+env('KERNEL', '6.14.11-4-pve')+', x86_64: '+env('DKMS', 'installed'))
elif name == 'lsmod': out(env('LSMOD', 'Module Size Used by'))
elif name == 'nvidia-smi':
    if env('SMI_FAIL'): sys.exit(1)
    out(env('SMI', '00000000:18:00.0, 550.163.01, Fixture GPU, 42, 0, 0, 8192'))
elif name == 'nvidia-detect': out(env('DETECT', 'It is recommended to install the\n    nvidia-driver\npackage.'))
elif name == 'nvtop': out('nvtop fixture')
elif name == 'mokutil': out(env('SECURE_BOOT', 'SecureBoot disabled'))
elif name == 'flock':
    if env('LOCKED'): sys.exit(1)
elif name == 'curl':
    dest = pathlib.Path(args[args.index('-o')+1]); dest.write_text('toolkit-key')
elif name == 'gpg': pathlib.Path(args[args.index('-o')+1]).write_text('keyring')
elif name == 'nvidia-ctk':
    path = pathlib.Path(next(a.split('=',1)[1] for a in args if a.startswith('--config=')))
    data = json.loads(path.read_text()); data.setdefault('runtimes', {})['nvidia']={'path':'nvidia-container-runtime','runtimeArgs':[]}
    path.write_text(json.dumps(data))
elif name == 'docker':
    if env('DOCKER_DOWN'): sys.exit(1)
    out('["name=rootless"]' if env('ROOTLESS') else ('["name=seccomp"]' if 'SecurityOptions' in ' '.join(args) else '{"nvidia":{"path":"nvidia-container-runtime"}}'))
elif name == 'systemctl':
    count = root/'restarts'; n=int(count.read_text()) if count.exists() else 0
    count.write_text(str(n+1))
    if env('RESTART_FAIL') and n == 0: sys.exit(1)
else: sys.exit('unhandled stub: '+name)
'''


class NvidiaRunnerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="gpu-nvidia-test-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        for cmd in ('id', 'dpkg', 'uname', 'pveversion', 'systemd-detect-virt', 'dpkg-query',
                    'apt-cache', 'apt-get', 'modprobe', 'modinfo', 'dkms', 'lsmod',
                    'nvidia-smi', 'nvidia-detect', 'nvtop', 'mokutil', 'flock', 'curl',
                    'gpg', 'nvidia-ctk', 'docker', 'systemctl'):
            path = self.bin / cmd
            path.write_text(STUB)
            path.chmod(0o755)
        (self.root / 'etc').mkdir()
        (self.root / 'etc/os-release').write_text('ID=debian\nVERSION_CODENAME=trixie\n')
        self.env = dict(os.environ, PROXMOX_NVIDIA_ROOT=str(self.root),
                        PATH=str(self.bin)+os.pathsep+os.environ['PATH'], LC_ALL='C')
        self.gpu()

    def gpu(self, bdf='0000:18:00.0', driver='nvidia', vendor='0x10de'):
        path = self.root / 'sys/bus/pci/devices' / bdf
        path.mkdir(parents=True, exist_ok=True)
        for name, value in dict(vendor=vendor, device='0x1eb8', **{'class':'0x030000'}).items():
            (path/name).write_text(value+'\n')
        link = path/'driver'
        if link.is_symlink(): link.unlink()
        if driver: link.symlink_to(self.root/'sys/bus/pci/drivers'/driver)
        return path

    def run_runner(self, *args, success=True, **overrides):
        env = dict(self.env, **{'FAKE_'+key:str(value) for key,value in overrides.items()})
        result = subprocess.run(['bash', str(RUNNER), *args], env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(result.returncode == 0, success, result.stdout)
        return result.stdout

    def commands(self):
        path = self.root/'commands'
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def mutations(self):
        return [c for c in self.commands() if c[0] in ('apt-get', 'systemctl', 'nvidia-ctk')
                and '-s' not in c]

    def state(self):
        return json.loads((self.root/'var/lib/proxmox-gpu-nvidia/result.json').read_text())

    def test_native_install_and_rerun(self):
        self.assertIn('result=native-ready', self.run_runner())
        self.assertEqual(self.state()['devices'][0]['driver'], 'nvidia')
        self.assertIn('result=native-ready', self.run_runner())
        self.assertTrue(any('proxmox-headers-6.14.11-4-pve' in c for c in self.commands()))

    def test_dry_run_and_check_do_not_mutate(self):
        self.run_runner('--dry-run')
        self.run_runner('--check')
        self.assertFalse(self.mutations())
        self.assertFalse((self.root/'var').exists())
        self.assertFalse((self.root/'etc/ansible').exists())

    def test_tools_only_and_vfio_never_install_drivers(self):
        self.gpu(driver='vfio-pci')
        self.assertIn('result=vfio-owned', self.run_runner())
        self.assertEqual(self.state()['state'], 'vfio-owned')
        self.run_runner('--check', success=False)
        self.assertFalse(any(any('dkms' in a or 'headers' in a for a in c) for c in self.mutations()))
        self.assertFalse(any(c[0]=='modprobe' for c in self.commands()))

    def test_tools_only_explicit(self):
        self.run_runner('--tools-only')
        self.assertEqual(self.state()['state'], 'tools-installed')
        self.assertFalse(any(any('dkms' in a or 'headers' in a for a in c) for c in self.mutations()))

    def test_debian_module_layout_and_legitimate_install_aliases(self):
        config='install nvidia modprobe -i nvidia-current $CMDLINE_OPTS\ninstall nvidia_uvm modprobe -i nvidia-current-uvm $CMDLINE_OPTS'
        self.run_runner(DEBIAN_LAYOUT='1',MODCONFIG=config)
        self.assertEqual(self.state()['state'], 'native-ready')
        self.run_runner('--check',DEBIAN_LAYOUT='1')
        self.run_runner(success=False,MODCONFIG='install nvidia /bin/false')

    def test_package_removal_and_unexpected_driver_are_rejected(self):
        self.run_runner('--tools-only', success=False, APT_PLAN='Remv proxmox-ve [9.0]')
        self.run_runner('--tools-only', success=False, APT_PLAN='Inst nvidia-kernel-dkms (550 Debian)')
        self.assertFalse(self.mutations())

    def test_missing_headers_and_wrong_origin_before_install(self):
        self.run_runner(success=False, MISSING_CANDIDATE='proxmox-headers-6.14.11-4-pve')
        self.run_runner(success=False, ORIGIN='https://foreign.example/cuda')
        self.assertFalse(self.mutations())

    def test_native_blacklist_and_foreign_override_refused(self):
        self.run_runner(success=False, MODCONFIG='blacklist nvidia\n')
        self.run_runner(success=False, MODCONFIG='options vfio-pci ids=10de:1eb8')
        path = self.gpu()
        (path/'driver_override').write_text('vfio-pci\n')
        self.run_runner(success=False)
        self.assertFalse(self.mutations())

    def test_rootless_and_invalid_docker_config_fail_before_packages(self):
        self.guest()
        self.run_runner('--target','guest','--docker','--restart-docker',success=False,ROOTLESS='1')
        config=self.root/'etc/docker/daemon.json'; config.parent.mkdir()
        config.write_text('invalid json')
        self.run_runner('--target','guest','--docker','--restart-docker',success=False)
        self.assertFalse(self.mutations())

    def test_secure_boot_and_wrong_platform(self):
        (self.root/'sys/firmware/efi').mkdir(parents=True)
        self.run_runner(success=False, SECURE_BOOT='SecureBoot enabled')
        self.run_runner(success=False, PVE='pve-manager/8.4.0/test')
        self.run_runner(success=False, CONTAINER='lxc')
        self.assertFalse(self.mutations())

    def test_unsupported_gpu_and_dkms_failures_do_not_claim_readiness(self):
        self.run_runner(success=False, DETECT='Legacy GPU; use nvidia-tesla-470-driver')
        self.run_runner(success=False, DKMS='added')
        self.run_runner(success=False, APT_FAIL='1')
        self.assertFalse((self.root/'var/lib/proxmox-gpu-nvidia/result.json').exists())

    def test_driver_mismatch_missing_gpu_and_nouveau_require_reboot(self):
        self.run_runner(MODULE_VERSION='570.0')
        self.assertEqual(self.state()['state'], 'reboot-required')
        self.run_runner('--check', success=False, SMI='00000000:19:00.0, 550.163.01, Other GPU, 42, 0, 0, 8192')
        self.gpu(driver='nouveau')
        self.run_runner(LSMOD='nouveau 123 0')
        self.assertEqual(self.state()['state'], 'reboot-required')
        self.run_runner('--check', success=False)

    def test_inventory_mixed_vendor_and_multiple_nvidia(self):
        self.gpu('0000:19:00.0', vendor='0x1002', driver='amdgpu')
        self.gpu('0000:20:00.0', driver='vfio-pci')
        self.run_runner()
        self.assertEqual(len(self.state()['devices']), 2)
        self.assertEqual(self.state()['state'], 'vfio-owned')

    def test_argument_conflicts(self):
        for args in [('--blacklist', '--yes'), ('--check', '--blacklist'),
                     ('--target',), ('--target', 'container'), ('--docker',),
                     ('--restart-docker',), ('--target','guest','--blacklist','--yes')]:
            self.run_runner(*args, success=False)
        self.assertFalse(self.mutations())

    def guest(self):
        (self.bin/'pveversion').unlink()
        self.env['FAKE_VM']='kvm'
        self.env['FAKE_KERNEL']='6.12.0-amd64'

    def test_guest_driver_path(self):
        self.guest()
        self.run_runner('--target', 'guest')
        self.assertEqual(self.state()['state'], 'native-ready')
        self.assertTrue(any('linux-headers-6.12.0-amd64' in c for c in self.commands()))

    def test_guest_docker_approval_and_preservation(self):
        self.guest()
        config=self.root/'etc/docker/daemon.json'; config.parent.mkdir()
        config.write_text(json.dumps({'log-driver':'local', 'data-root':'/srv/docker'}))
        self.run_runner('--target','guest','--docker',success=False)
        self.assertFalse(self.mutations())
        self.run_runner('--target','guest','--docker','--restart-docker')
        data=json.loads(config.read_text())
        self.assertEqual(data['data-root'], '/srv/docker')
        self.assertEqual(data['log-driver'], 'local')
        self.assertIn('nvidia', data['runtimes'])
        self.run_runner('--target','guest','--docker','--restart-docker')
        self.assertEqual((self.root/'restarts').read_text(), '1')

    def test_guest_docker_restart_failure_restores_config(self):
        self.guest()
        config=self.root/'etc/docker/daemon.json'; config.parent.mkdir()
        before={'log-driver':'local'}; config.write_text(json.dumps(before))
        self.run_runner('--target','guest','--docker','--restart-docker',success=False,RESTART_FAIL='1')
        self.assertEqual(json.loads(config.read_text()), before)

    def test_recovery_refuses_foreign_and_mixed_state(self):
        state=self.root/'etc/ansible/proxmox/gpu-passthrough/host.state'
        self.run_runner('--restore-native','--yes',success=False)
        state.parent.mkdir(parents=True, exist_ok=True)
        state.write_text(json.dumps({'format':4,'gpu_function_records':[{'vendor_id':'0x1002'}]}))
        self.run_runner('--restore-native','--yes',success=False)
        self.assertFalse(self.mutations())

    def test_passthrough_delegation_uses_existing_runner(self):
        # Source the real adapter and replace only the external runner process.
        delegate=self.root/'delegate.sh'
        delegate.write_text('printf "%s\\n" "$@" > "${PROXMOX_NVIDIA_ROOT}/delegate.args"\n')
        env=dict(self.env, PROXMOX_NVIDIA_SOURCE_ONLY='1')
        script='source "$1"; TMP_ROOT="${PROXMOX_NVIDIA_ROOT}/scratch"; mkdir -p "$TMP_ROOT"; PASSTHROUGH_RUNNER="$2"; passthrough.runner() { :; }; parse --blacklist --yes --allow-host-display-loss; ownership'
        p=subprocess.run(['bash','-c',script,'bash',str(RUNNER),str(delegate)],env=env,capture_output=True,text=True)
        self.assertEqual(p.returncode,0,p.stdout+p.stderr)
        args=(self.root/'delegate.args').read_text().splitlines()
        self.assertEqual(args[:2], ['--action','prepare'])
        self.assertIn('--blacklist-nvidia',args)
        self.assertNotIn('--reboot',args)


if __name__ == '__main__':
    unittest.main(verbosity=2)
