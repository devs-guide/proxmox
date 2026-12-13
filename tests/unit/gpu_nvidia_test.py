#!/usr/bin/env python3
"""Run the shipped NVIDIA installer with external commands/sysfs isolated."""
import hashlib
import json
import os
import pty
import select
import signal
import sys
import time
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

if sys.platform != 'linux' or os.environ.get('GITHUB_ACTIONS') != 'true' or sys.version_info[:2] != (3, 13):
    raise SystemExit('NVIDIA fixtures require the pinned Linux GitHub Actions / Python 3.13 environment')

ROOT = Path(__file__).resolve().parents[2]
RUNNER = ROOT / 'setup/gpu/nvidia.sh'
VERSION = json.loads((ROOT / 'setup/gpu/nvidia.catalog.json').read_text())['releases'][0]['version']
ARCHIVE = b'#!/bin/sh\nexec fake-extract "$@"\n'
STUB = r'''#!/usr/bin/env python3
import json, os, pathlib, shutil, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
root = pathlib.Path(os.environ['PROXMOX_NVIDIA_ROOT'])
version = os.environ['FIXTURE_VERSION']
with (root/'commands').open('a') as f: f.write(json.dumps([name]+args)+'\n')
def env(key, default=''): return os.environ.get('FAKE_'+key, default)
def out(value): print(value)
def put(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value)
def installed(): return (root/'installed').exists()
def flavor(): return (root/'installed').read_text() if installed() else 'open'
def devices(): return sorted((root/'sys/bus/pci/devices').iterdir())
def owner(path): return pathlib.Path(os.readlink(path/'driver')).name if (path/'driver').is_symlink() else 'unbound'
def load():
    put(root/'sys/module/nvidia/version',env('LOADED_VERSION',version))
    put(root/'proc/driver/nvidia/version','NVRM version: NVIDIA UNIX '+('Open Kernel Module' if flavor()=='open' else 'Kernel Module')+' '+version)
    dev=root/'dev'; dev.mkdir(exist_ok=True)
    (dev/'nvidiactl').symlink_to('/dev/null') if not (dev/'nvidiactl').exists() else None
    for i,path in enumerate(p for p in devices() if owner(p)!='vfio-pci'):
        if (path/'driver').is_symlink(): (path/'driver').unlink()
        (path/'driver').symlink_to(root/'sys/bus/pci/drivers/nvidia')
        node=dev/('nvidia'+str(i))
        if not node.exists(): node.symlink_to('/dev/null')
if name == 'id': out('0')
elif name == 'dpkg': out(env('ARCH','amd64'))
elif name == 'uname': out(env('KERNEL','7.0.14-33-pve'))
elif name == 'pveversion': out(env('PVE','pve-manager/9.3.1/fixture'))
elif name == 'systemd-detect-virt': out(env('CONTAINER','none') if '--container' in args else env('VM','none'))
elif name == 'dpkg-query':
    if 'binary:Package' in args[-1]:
        if 'Version' in args[-1]:
            base=['python3','jq','curl','ca-certificates','pciutils','kmod','nvtop']
            if env('MISSING_NVTOP'): base.remove('nvtop')
            build=['build-essential','pkg-config','libglvnd-dev','proxmox-headers-'+env('KERNEL','7.0.14-33-pve')]
            if (root/'prerequisites').exists() or installed(): base+=build
            if not (root/'dkms-missing').exists() or (root/'dkms-package').exists(): base+=['dkms']
            out('\n'.join(p+'\tinstalled\t1.0-fixture' for p in base))
        else: out(env('PACKAGE_ROWS','' if installed() else 'nvidia-smi\tinstalled\nlibnvidia-ml1\tinstalled'))
    elif 'Status-Status' in args[-2]:
        if args[-1]!='dkms':
            build=args[-1] in ('build-essential','pkg-config','libglvnd-dev') or args[-1].startswith('proxmox-headers-')
            out('installed' if not build or (root/'prerequisites').exists() or installed() else 'not-installed'); sys.exit(0)
        if (root/'dkms-missing').exists() and not (root/'dkms-package').exists(): sys.exit(1)
        out('installed')
    else: out('3.2.0-1' if args[-1]=='nvtop' else ('' if installed() else '550.163.01-2'))
elif name == 'apt-cache':
    out('  Candidate: '+ ('(none)' if env('MISSING_CANDIDATE') in (args[-1],'all') else '1.0-fixture'))
    if env('POLICY_STREAM'):
        import signal
        signal.signal(signal.SIGPIPE,signal.SIG_DFL)
        sys.stdout.flush()
        for _ in range(256): sys.stdout.write('  version table data '+('x'*8192)+'\n')
        sys.stdout.flush()
    if env('POLICY_FAIL'): sys.exit(37)
elif name == 'apt-get':
    if '-s' in args:
        out(env('REMOVE_PLAN' if 'purge' in args else 'APT_PLAN',''))
    else:
        if env('APT_FAIL') or ('purge' in args and env('REMOVE_FAIL')): sys.exit(12)
        if 'install' in args:
            put(root/'prerequisites','installed')
            put(root/('lib/modules/'+env('KERNEL','7.0.14-33-pve')+'/build/Makefile'),'# fixture kernel headers\n')
            if 'dkms' in args and not env('SKIP_DKMS'):
                shutil.copyfile(root/'bin/dkms.template',root/'bin/dkms')
                (root/'bin/dkms').chmod(0o755)
                put(root/'dkms-package','installed')
elif name == 'modprobe':
    if '--showconfig' in args:
        if env('MODCONFIG_FAIL'): sys.exit(37)
        out(env('MODCONFIG'))
    elif env('MODPROBE_FAIL'): sys.exit(1)
    elif args==['nvidia']: load()
elif name == 'modinfo':
    if not installed() or env('MODINFO_FAIL'): sys.exit(1)
    out(env('MODULE_VERSION',version) if 'version' in args else env('LICENSE','NVIDIA' if flavor()=='proprietary' else 'Dual MIT/GPL'))
elif name == 'dkms':
    if installed(): out('nvidia/'+version+', '+env('DKMS_KERNEL',env('KERNEL','7.0.14-33-pve'))+', x86_64: '+env('DKMS','installed'))
elif name == 'lsmod': out(env('LSMOD','Module Size Used by'))
elif name == 'nvidia-smi':
    if not installed() or env('SMI_FAIL'): sys.exit(1)
    if '--version' in args: out('NVIDIA-SMI version : '+env('SMI_VERSION',version)); sys.exit(0)
    rows=[]
    for i,path in enumerate(p for p in devices() if owner(p)!='vfio-pci'):
        rows.append('0000'+path.name+', '+env('SMI_VERSION',version)+', '+str(i)+', Fixture GPU, N/A, 0, 0, 8192')
    out(env('SMI','\n'.join(rows)))
elif name == 'nvtop':
    if env('REQUIRE_TTY') and not sys.stdin.isatty(): sys.exit('nvtop stdin is not a terminal')
    out('nvtop fixture')
elif name == 'mokutil': out(env('SECURE_BOOT','SecureBoot disabled'))
elif name == 'flock':
    if env('LOCKED'): sys.exit(1)
elif name == 'curl':
    dest=pathlib.Path(args[args.index('-o')+1]); url=next(a for a in args if a.startswith('http'))
    if url.endswith('.run'):
        dest.write_bytes(b'wrong' if env('CHECKSUM_FAIL') else b'#!/bin/sh\nexec fake-extract "$@"\n')
    elif '/setup/gpu/' in url or '/cli/gpu/' in url:
        prefix='setup/gpu/' if '/setup/gpu/' in url else 'cli/gpu/'
        relative=prefix+url.split('/'+prefix,1)[1]
        shutil.copyfile(pathlib.Path(os.environ['FIXTURE_REPO'])/relative,dest)
    else: dest.write_text('toolkit-key')
elif name == 'fake-extract':
    dest=pathlib.Path(args[args.index('--target')+1]); dest.mkdir()
    for k in ('kernel','kernel-open'): (dest/k).mkdir()
    shutil.copyfile(root/'bin/nvidia-installer',dest/'nvidia-installer'); (dest/'nvidia-installer').chmod(0o755)
elif name == 'make':
    if env('BUILD_FAIL'): out('fixture build failure'); sys.exit(2)
elif name == 'nvidia-installer':
    if env('INSTALL_FAIL'): out('fixture installation failure'); sys.exit(2)
    if not (pathlib.Path.cwd()/'kernel').exists(): sys.exit('installer must run from extracted directory')
    put(root/'installed',next(a.split('=',1)[1] for a in args if a.startswith('--kernel-module-type=')))
elif name == 'update-initramfs':
    if env('INITRAMFS_FAIL'): sys.exit(1)
elif name == 'depmod': pass
elif name == 'gpg': pathlib.Path(args[args.index('-o')+1]).write_text('keyring')
elif name == 'nvidia-ctk':
    path=pathlib.Path(next(a.split('=',1)[1] for a in args if a.startswith('--config=')))
    data=json.loads(path.read_text()); data.setdefault('runtimes',{})['nvidia']={'path':'nvidia-container-runtime','runtimeArgs':[]}; path.write_text(json.dumps(data))
elif name == 'docker':
    if env('DOCKER_DOWN'): sys.exit(1)
    out('["name=rootless"]' if env('ROOTLESS') else ('["name=seccomp"]' if 'SecurityOptions' in ' '.join(args) else '{"nvidia":{"path":"nvidia-container-runtime"}}'))
elif name == 'systemctl':
    path=root/'restarts'; n=int(path.read_text()) if path.exists() else 0; path.write_text(str(n+1))
    if env('RESTART_FAIL') and n==0: sys.exit(1)
else: sys.exit('unhandled fixture command: '+name)
'''


class NvidiaRunnerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='gpu-nvidia-test-')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repo = self.root / 'repo'
        (self.repo / 'setup/gpu').mkdir(parents=True)
        for name in ('nvidia.sh', 'nvidia.native.sh', 'nvidia.catalog.json', 'nvidia.supported-gpus.json', 'bootstrap.sh', 'profiles.catalog.json'):
            shutil.copyfile(ROOT / 'setup/gpu' / name, self.repo / 'setup/gpu' / name)
        (self.repo / 'cli/gpu').mkdir(parents=True)
        for name in ('host.py', 'discovery.sh'):
            shutil.copyfile(ROOT / 'cli/gpu' / name, self.repo / 'cli/gpu' / name)
        catalog = json.loads((self.repo / 'setup/gpu/nvidia.catalog.json').read_text())
        catalog['releases'][0]['sha256'] = hashlib.sha256(ARCHIVE).hexdigest()
        (self.repo / 'setup/gpu/nvidia.catalog.json').write_text(json.dumps(catalog))
        self.runner = self.repo / 'setup/gpu/nvidia.sh'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        for name in ('id', 'dpkg', 'uname', 'pveversion', 'systemd-detect-virt', 'dpkg-query',
                     'apt-cache', 'apt-get', 'modprobe', 'modinfo', 'dkms', 'lsmod', 'nvidia-smi',
                     'nvtop', 'mokutil', 'flock', 'curl', 'fake-extract', 'make', 'nvidia-installer',
                     'update-initramfs', 'depmod', 'gpg', 'nvidia-ctk', 'docker', 'systemctl'):
            path = self.bin / name
            path.write_text(STUB)
            path.chmod(0o755)
        (self.bin / 'dkms.template').write_text(STUB)
        (self.root / 'etc').mkdir()
        (self.root / 'etc/os-release').write_text('ID=debian\nVERSION_CODENAME=trixie\n')
        self.env = dict(os.environ, PROXMOX_NVIDIA_ROOT=str(self.root),
                        FIXTURE_REPO=str(self.repo), FIXTURE_VERSION=VERSION,
                        PATH=str(self.bin) + os.pathsep + os.environ['PATH'], LC_ALL='C')
        self.gpu()

    def gpu(self, bdf='0000:18:00.0', device='0x2204', driver='unbound', vendor='0x10de', subvendor='0x0000', subdevice='0x0000'):
        path = self.root / 'sys/bus/pci/devices' / bdf
        path.mkdir(parents=True, exist_ok=True)
        for key, value in dict(vendor=vendor, device=device, subsystem_vendor=subvendor,
                               subsystem_device=subdevice, **{'class': '0x030000'}).items():
            (path / key).write_text(value + '\n')
        link = path / 'driver'
        if link.is_symlink(): link.unlink()
        if driver != 'unbound': link.symlink_to(self.root / 'sys/bus/pci/drivers' / driver)
        return path

    def run_runner(self, *args, success=True, streamed=False, **overrides):
        env = dict(self.env, **{'FAKE_' + k: str(v) for k, v in overrides.items()})
        command = ['bash', '-s', '--', *args] if streamed else ['bash', str(self.runner), *args]
        p = subprocess.run(command, input=self.runner.read_text() if streamed else None, env=env,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.assertEqual(p.returncode == 0, success, p.stdout)
        return p.stdout

    def commands(self):
        path = self.root / 'commands'
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def mutations(self):
        return [c for c in self.commands() if c[0] in ('apt-get', 'make', 'nvidia-installer',
                'update-initramfs', 'depmod', 'systemctl', 'nvidia-ctk') and '-s' not in c]

    def state(self):
        return json.loads((self.root / 'var/lib/proxmox-gpu-nvidia/result.json').read_text())

    def ready(self, flavor='open'):
        (self.root / 'installed').write_text(flavor)
        subprocess.run([str(self.bin / 'modprobe'), 'nvidia'], env=self.env, check=True)
        (self.root / 'commands').unlink()

    def clear_commands(self):
        (self.root / 'commands').unlink(missing_ok=True)

    def without_dkms(self):
        # Remove the executable and exclude the runner image's entire PATH.
        # Only explicitly selected basic utilities and external-command stubs
        # remain, so a system DKMS cannot accidentally satisfy the test.
        (self.bin / 'dkms').unlink()
        (self.root / 'dkms-missing').write_text('absent')
        utilities = self.root / 'utilities'
        utilities.mkdir()
        for name in ('bash', 'sh', 'python3', 'dirname', 'basename', 'readlink', 'mkdir', 'cat', 'jq',
                     'awk', 'grep', 'tr', 'install', 'mktemp', 'rm', 'cp', 'mv',
                     'date', 'sha256sum', 'sort', 'hostname'):
            executable = shutil.which(name)
            self.assertIsNotNone(executable, name)
            (utilities / name).symlink_to(executable)
        self.env['PATH'] = str(self.bin) + os.pathsep + str(utilities)

    def test_fresh_host_installs_absent_dkms_and_resumes_after_reboot(self):
        self.without_dkms()
        self.gpu(device='0x1c30', driver='nouveau')
        output = self.run_runner(streamed=True, LSMOD='nouveau 123 0')
        self.assertIn('default setup will install dkms', output)
        self.assertIn('DKMS and build prerequisites installed', output)
        self.assertNotIn('Missing dkms', output)
        self.assertTrue((self.bin / 'dkms').is_file())
        self.assertEqual(self.state()['state'], 'reboot-required')
        commands = self.commands()
        install = next(i for i,c in enumerate(commands) if c[0]=='apt-get' and 'install' in c and '-s' not in c)
        build = next(i for i,c in enumerate(commands) if c[0]=='make')
        self.assertIn('dkms', commands[install])
        self.assertLess(install, build)
        self.gpu(device='0x1c30')
        self.run_runner(streamed=True)
        self.assertEqual(self.state()['state'], 'native-ready')

    def test_fresh_host_read_only_modes_do_not_install_dkms(self):
        self.without_dkms()
        output = self.run_runner('--check', success=False)
        self.assertIn('Missing dkms', output)
        self.assertIn('exit=4 stage=verification', output)
        self.assertIn('dkms', self.run_runner('--dry-run'))
        self.assertFalse((self.bin / 'dkms').exists())
        self.assertFalse(self.mutations())
        self.assertFalse((self.root / 'var').exists())

    def test_failed_or_incomplete_dkms_installation_is_explicit(self):
        self.without_dkms()
        self.gpu(driver='nouveau')
        output = self.run_runner(success=False, APT_FAIL='1')
        self.assertIn('exit=1 stage=prerequisites', output)
        self.assertEqual(self.state()['stage'], 'prerequisites')
        output = self.run_runner(success=False, SKIP_DKMS='1')
        self.assertIn('dkms is not installed', output)
        self.assertFalse((self.root / 'etc/modprobe.d/proxmox-nvidia-native.conf').exists())
        self.assertFalse(any(c[0] in ('make','nvidia-installer','update-initramfs') for c in self.commands()))

    def test_streaming_candidate_output_is_drained_and_query_failure_is_reported(self):
        self.without_dkms()
        output = self.run_runner('--dry-run', POLICY_STREAM='1')
        self.assertIn('Matching header candidate found', output)
        output = self.run_runner(success=False, POLICY_STREAM='1', POLICY_FAIL='1')
        self.assertIn('APT candidate query failed', output)
        self.assertIn('exit=37', output)
        self.assertIn('exit=1 stage=header-lookup', output)
        self.assertFalse(self.mutations())

    def test_unexpected_exit_before_logging_reports_stage_and_status(self):
        output = self.run_runner(success=False, MODCONFIG_FAIL='1')
        self.assertIn('exit=37 stage=compatibility', output)
        self.assertFalse((self.root / 'var/lib/proxmox-gpu-nvidia').exists())
        shared = json.loads((self.root / 'var/lib/proxmox-gpu/result.json').read_text())
        self.assertEqual(shared['state'], 'failed')
        self.assertFalse(self.mutations())

    def test_native_install_and_idempotent_rerun(self):
        self.assertIn('result=native-ready', self.run_runner())
        state = self.state()
        self.assertEqual(state['schema_version'], 2)
        self.assertEqual(state['kernel'], '7.0.14-33-pve')
        self.assertEqual(state['module_flavor'], 'open')
        self.assertEqual(state['devices'][0]['status'], 'available')
        self.assertTrue(any('proxmox-headers-7.0.14-33-pve' in c for c in self.commands()))
        self.assertTrue(any(c[0] == 'nvidia-installer' and '--dkms' in c for c in self.commands()))
        self.clear_commands()
        self.assertIn('already ready', self.run_runner())
        self.assertFalse(any(c[0] in ('make', 'nvidia-installer', 'update-initramfs') for c in self.commands()))

    def test_tools_only_does_not_touch_driver_userspace_or_modules(self):
        self.run_runner('--tools-only')
        self.assertEqual(self.state()['state'], 'tools-installed')
        # nvtop is already installed in this fixture; the shared resolver is a no-op.
        self.assertEqual(self.mutations(), [])
        self.assertFalse((self.root / 'installed').exists())
        self.ready()
        self.clear_commands()
        self.run_runner('--tools-only')
        self.assertFalse(any('libnvidia-ml1' in c or 'nvidia-smi' in c for c in self.mutations()))

    def test_nouveau_preparation_and_resume_with_stale_schema_one(self):
        self.gpu(device='0x1c30', driver='nouveau')
        facts = self.root / 'var/lib/proxmox-gpu-nvidia'
        facts.mkdir(parents=True)
        (facts / 'result.json').write_text(json.dumps({'schema_version': 1, 'kernel': '7.0.2-6-pve', 'state': 'tools-installed'}))
        self.run_runner(LSMOD='nouveau 123 0')
        state = self.state()
        self.assertEqual(state['state'], 'reboot-required')
        self.assertEqual(state['release'], VERSION)
        self.assertEqual(state['module_flavor'], 'proprietary')
        self.assertFalse(any(c[0] == 'nvidia-installer' or (c[0] == 'apt-get' and 'purge' in c and '-s' not in c) for c in self.commands()))
        conf = self.root / 'etc/modprobe.d/proxmox-nvidia-native.conf'
        self.assertIn('blacklist nouveau', conf.read_text())
        self.gpu(device='0x1c30')  # Simulate the requested manual reboot.
        self.clear_commands()
        self.run_runner()
        self.assertEqual(self.state()['state'], 'native-ready')
        self.assertTrue(any(c[0] == 'nvidia-installer' and '--kernel-module-type=proprietary' in c for c in self.commands()))

    def test_generations_and_mixed_flavor_selection(self):
        # Examples exercise vendor PCI metadata, not a production model allowlist.
        for device, expected in [('0x1c30', 'proprietary'), ('0x1db4', 'proprietary'),
                                 ('0x2204', 'open'), ('0x2684', 'open'), ('0x2b85', 'open')]:
            self.gpu(device=device)
            out = self.run_runner('--dry-run')
            self.assertIn('module_flavor=' + expected, out)
        self.gpu(device='0x1c30')
        self.gpu('0000:20:00.0', device='0x2204')
        self.gpu('0000:21:00.0', device='0x2684')
        self.assertIn('module_flavor=proprietary', self.run_runner('--dry-run'))
        self.gpu(device='0x2684')
        self.gpu('0000:22:00.0', device='0x2b85')
        self.assertIn('module_flavor=open', self.run_runner('--dry-run'))
        self.assertFalse(self.mutations())

    def test_unknown_legacy_and_incompatible_devices_fail_before_install(self):
        for device in ('0xffff', '0x0020'):
            self.gpu(device=device)
            self.assertIn('unsupported', self.run_runner(success=False))
        self.gpu(device='0x1c30')
        self.gpu('0000:20:00.0', device='0x2b85')
        self.assertIn('incompatible', self.run_runner(success=False))
        self.assertFalse(self.mutations())
        self.assertFalse((self.root / 'etc/modprobe.d/proxmox-nvidia-native.conf').exists())

    def test_subsystem_specific_identity_cannot_match_other_vendor(self):
        self.gpu(device='0x137a')  # Only subsystem-specific records in vendor metadata.
        self.run_runner('--dry-run', success=False)
        self.gpu(device='0x137a', subvendor='0x17aa', subdevice='0x2232')
        self.run_runner('--dry-run')
        self.assertFalse(self.mutations())

    def test_vfio_devices_do_not_block_other_host_gpus(self):
        vfio = self.gpu('0000:20:00.0', device='0x1c30', driver='vfio-pci')
        self.gpu(device='0x2b85')
        self.run_runner()
        self.assertEqual(Path(os.readlink(vfio / 'driver')).name, 'vfio-pci')
        self.assertEqual([d['status'] for d in self.state()['devices']], ['available', 'assigned-elsewhere'])
        self.run_runner('--check')

    def test_all_vfio_installs_only_nvtop_and_check_fails(self):
        self.gpu(driver='vfio-pci')
        self.run_runner()
        self.assertEqual(self.state()['state'], 'vfio-owned')
        self.assertEqual(self.mutations(), [])
        self.run_runner('--check', success=False)

    def test_dry_run_and_check_do_not_write_persistent_state(self):
        self.ready()
        self.run_runner('--dry-run')
        self.run_runner('--check')
        self.assertFalse(self.mutations())
        self.assertFalse((self.root / 'var').exists())
        self.assertFalse((self.root / 'etc/ansible').exists())

    def test_streamed_runner_fetches_declared_production_dependencies(self):
        self.run_runner('--dry-run', streamed=True)
        fetched = [c for c in self.commands() if c[0] == 'curl']
        self.assertEqual(len(fetched), 7)
        self.assertTrue(any('/nvidia.native.sh' in ' '.join(c) for c in fetched))
        self.assertFalse(self.mutations())

    def test_checksum_and_build_failures_preserve_nouveau(self):
        self.gpu(driver='nouveau')
        self.run_runner(success=False, CHECKSUM_FAIL='1')
        self.assertEqual(self.state()['stage'], 'download')
        self.assertTrue(any(c[0]=='apt-get' and 'proxmox-headers-7.0.14-33-pve' in c for c in self.mutations()))
        self.assertFalse(any(c[0] in ('make','nvidia-installer','update-initramfs') for c in self.commands()))
        self.clear_commands()
        self.run_runner(success=False, BUILD_FAIL='1')
        self.assertEqual(self.state()['stage'], 'build')
        self.assertFalse((self.root / 'etc/modprobe.d/proxmox-nvidia-native.conf').exists())
        self.assertFalse(any(c[0] == 'nvidia-installer' or (c[0] == 'apt-get' and 'purge' in c and '-s' not in c) for c in self.commands()))
        self.assertTrue(list((self.root / 'var/lib/proxmox-gpu-nvidia').glob('run.*/build.log')))

    def test_missing_headers_and_unsafe_apt_plans_refused(self):
        self.run_runner(success=False, MISSING_CANDIDATE='proxmox-headers-7.0.14-33-pve')
        self.run_runner(success=False, APT_PLAN='Remv proxmox-ve [9.0]')
        self.run_runner(success=False, REMOVE_PLAN='Remv proxmox-ve [9.0]')
        self.run_runner(success=False, REMOVE_PLAN='Purg proxmox-ve [9.0]')
        self.run_runner(success=False, APT_PLAN='Inst libnvidia-ml1 (550 Debian)')
        self.run_runner('--tools-only', success=False, MISSING_NVTOP='1', APT_PLAN='Inst nvidia-kernel-dkms (550 Debian)')
        self.assertFalse(self.mutations())

    def test_config_only_driver_packages_are_reconciled(self):
        self.run_runner(PACKAGE_ROWS='nvidia-kernel-support\tconfig-files', REMOVE_PLAN='Purg nvidia-kernel-support')
        self.assertEqual(self.state()['state'], 'native-ready')
        self.assertTrue(any(c == ['apt-get', '-y', 'purge', 'nvidia-kernel-support'] for c in self.commands()))

    def test_unrelated_managed_passthrough_state_is_preserved(self):
        state = self.root / 'etc/ansible/proxmox/gpu-passthrough/host.state'
        state.parent.mkdir(parents=True)
        original = json.dumps({'format': 4, 'gpu_function_records': [{'bdf': '0000:80:00.0', 'vendor_id': '0x1002'}]})
        state.write_text(original)
        self.run_runner('--dry-run')
        self.assertEqual(state.read_text(), original)
        state.write_text(json.dumps({'format': 4, 'gpu_function_records': [{'bdf': '0000:18:00.0', 'vendor_id': '0x10de'}]}))
        self.run_runner(success=False)
        self.assertFalse(self.mutations())

    def test_exact_nvidia_removal_and_installer_failure_are_recorded(self):
        self.run_runner(success=False, INSTALL_FAIL='1', REMOVE_PLAN='Remv nvidia-smi [550]\nRemv libnvidia-ml1 [550]')
        self.assertEqual(self.state()['stage'], 'installation')
        removals = [c for c in self.commands() if c[0] == 'apt-get' and 'purge' in c and '-s' not in c]
        self.assertEqual(removals, [['apt-get', '-y', 'purge', 'nvidia-smi', 'libnvidia-ml1']])
        self.assertTrue((self.root / 'var/lib/proxmox-gpu-nvidia/installation.json').exists())
        self.run_runner()  # A managed failed run may be resumed.
        self.assertEqual(self.state()['state'], 'native-ready')

    def test_foreign_nouveau_config_and_failed_initramfs(self):
        self.gpu(driver='nouveau')
        conf = self.root / 'etc/modprobe.d/proxmox-nvidia-native.conf'
        conf.parent.mkdir(parents=True)
        conf.write_text('# foreign\n')
        self.run_runner(success=False)
        self.assertEqual(conf.read_text(), '# foreign\n')
        conf.unlink()
        self.run_runner(success=False, INITRAMFS_FAIL='1')
        self.assertFalse(conf.exists())
        self.assertEqual(self.state()['state'], 'failed')

    def test_live_kernel_version_flavor_devices_and_nvml_required(self):
        self.ready()
        for kwargs in ({'DKMS': 'added'}, {'DKMS_KERNEL': 'old-pve'}, {'MODULE_VERSION': '550.0'},
                       {'SMI_VERSION': '550.0'}, {'SMI_FAIL': '1'}, {'LICENSE': 'NVIDIA'}):
            self.run_runner('--check', success=False, **kwargs)
        (self.root / 'dev/nvidiactl').unlink()
        self.run_runner('--check', success=False)
        (self.root / 'dev/nvidiactl').symlink_to('/dev/null')
        (self.root / 'dev/nvidia0').unlink()
        self.run_runner('--check', success=False)
        self.assertFalse(self.mutations())

    def test_missing_gpu_and_changed_kernel_are_not_hidden_by_saved_result(self):
        self.run_runner()
        before = (self.root / 'var/lib/proxmox-gpu-nvidia/result.json').read_bytes()
        self.run_runner('--check', success=False, SMI='00000000:77:00.0, '+VERSION+', 0, Other, N/A, 0, 0, 8192')
        self.run_runner('--check', success=False, KERNEL='7.1.0-other-pve', DKMS_KERNEL='7.0.14-33-pve')
        self.assertEqual((self.root / 'var/lib/proxmox-gpu-nvidia/result.json').read_bytes(), before)

    def test_existing_driver_replacement_never_unloads_live_modules(self):
        self.ready()
        self.run_runner(success=False, MODULE_VERSION='550.0')
        self.assertFalse(self.mutations())
        self.assertFalse(any(c[0] in ('rmmod', 'reboot') or '-r' in c for c in self.commands() if c[0] == 'modprobe'))

    def test_module_load_and_dkms_failures_never_report_readiness(self):
        self.run_runner(success=False, MODPROBE_FAIL='1')
        self.assertEqual(self.state()['stage'], 'module-load')
        (self.root / 'installed').unlink()
        self.run_runner(success=False, DKMS='added')
        self.assertEqual(self.state()['stage'], 'installation')

    def test_foreign_install_blacklists_overrides_and_secure_boot_refused(self):
        path = self.root / 'var/log/nvidia-installer.log'
        path.parent.mkdir(parents=True)
        path.write_text('foreign')
        self.run_runner(success=False)
        path.unlink()
        self.run_runner(success=False, MODCONFIG='blacklist nvidia\n')
        self.run_runner(success=False, MODCONFIG='install nvidia /bin/false')
        self.run_runner(success=False, MODCONFIG='options vfio-pci ids=10de:2204')
        self.run_runner(success=False, MODCONFIG='options vfio_pci ids=10DE:2204:10DE:1340')
        self.gpu().joinpath('driver_override').write_text('vfio-pci\n')
        self.run_runner(success=False)
        self.gpu().joinpath('driver_override').unlink()
        (self.root / 'sys/firmware/efi').mkdir(parents=True)
        self.run_runner(success=False, SECURE_BOOT='SecureBoot enabled')
        self.assertFalse(self.mutations())

    def test_platform_and_argument_checks(self):
        self.run_runner(success=False, PVE='pve-manager/8.4.0/test')
        self.run_runner(success=False, CONTAINER='lxc')
        for args in [('--blacklist', '--yes'), ('--check', '--blacklist'), ('--target',),
                     ('--target', 'container'), ('--docker',), ('--restart-docker',),
                     ('--monitor', '--tools-only'), ('--monitor', '--dry-run')]:
            self.run_runner(*args, success=False)
        self.assertFalse(self.mutations())

    def test_monitor_requires_controlling_terminal_after_live_check(self):
        self.ready()
        # start_new_session removes any controlling terminal without changing
        # production terminal discovery or substituting a test-only TTY path.
        p = subprocess.run(['bash', str(self.runner), '--monitor'], env=self.env,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, start_new_session=True)
        self.assertNotEqual(p.returncode, 0)
        self.assertIn('requires a controlling terminal', p.stdout)
        self.assertFalse(self.mutations())

    def test_streamed_monitor_attaches_nvtop_to_real_terminal(self):
        self.ready()
        read_fd, write_fd = os.pipe()
        pid, terminal = pty.fork()
        if pid == 0:
            os.close(write_fd)
            os.dup2(read_fd, 0)
            os.close(read_fd)
            os.execvpe('bash', ['bash', '-s', '--', '--monitor'], dict(self.env, FAKE_REQUIRE_TTY='1'))
        os.close(read_fd)
        output = bytearray()
        try:
            os.write(write_fd, self.runner.read_bytes())
            os.close(write_fd)
            deadline = time.monotonic() + 15
            while time.monotonic() < deadline:
                ready, _, _ = select.select([terminal], [], [], 0.2)
                if not ready:
                    continue
                try:
                    chunk = os.read(terminal, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                output.extend(chunk)
            else:
                os.kill(pid, signal.SIGKILL)
                self.fail('monitor did not finish: ' + output.decode(errors='replace'))
            _, status = os.waitpid(pid, 0)
            self.assertEqual(status, 0, output.decode(errors='replace'))
            self.assertIn('nvtop fixture', output.decode())
            self.assertTrue(any(c[0] == 'nvtop' for c in self.commands()))
            self.assertFalse(self.mutations())
        finally:
            os.close(terminal)

    def test_catalog_metadata_checksum_and_official_url_enforced(self):
        metadata = self.repo / 'setup/gpu/nvidia.supported-gpus.json'
        metadata.write_text(metadata.read_text() + ' ')
        self.assertIn('metadata checksum', self.run_runner(success=False))
        shutil.copyfile(ROOT / 'setup/gpu/nvidia.supported-gpus.json', metadata)
        catalog = self.repo / 'setup/gpu/nvidia.catalog.json'
        data = json.loads(catalog.read_text())
        data['releases'][0]['url'] = 'https://example.invalid/driver.run'
        catalog.write_text(json.dumps(data))
        self.assertIn('pinned official', self.run_runner(success=False))
        self.assertFalse(self.mutations())

    def test_shared_publication_path_policy(self):
        helper = ROOT / 'actions/feature.refs.sh'
        for ref, expected in [('setup/gpu/nvidia.native.sh', 'setup/gpu/nvidia.native.sh'),
                              ('setup/gpu/nvidia.catalog.json', 'setup/gpu/nvidia.catalog.json'),
                              ('cli/gpu/common.sh', 'cli/gpu/common.sh'),
                              ('proxmox/helper/vm.gpu.yml', 'ansible/proxmox/helper/vm.gpu.yml'),
                              ('ansible/debian/node.yml', 'ansible/debian/node.yml')]:
            p = subprocess.run(['bash', '-c', 'source "$1"; feature.support.path "$2"',
                                'bash', str(helper), ref], capture_output=True, text=True)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(p.stdout, expected + '\n')
        for ref in ('../secret', '/etc/passwd', 'setup//gpu/file', 'setup/file with spaces',
                    'setup/file\tname', 'setup/file\r\n', ''):
            p = subprocess.run(['bash', '-c', 'source "$1"; feature.support.path "$2"',
                                'bash', str(helper), ref], capture_output=True, text=True)
            self.assertNotEqual(p.returncode, 0, ref)

    def guest(self):
        (self.bin / 'pveversion').unlink()
        self.env['FAKE_VM'] = 'kvm'
        self.env['FAKE_KERNEL'] = '6.12.0-amd64'

    def test_guest_and_existing_docker_behavior(self):
        self.guest()
        config = self.root / 'etc/docker/daemon.json'
        config.parent.mkdir()
        config.write_text(json.dumps({'log-driver': 'local', 'data-root': '/srv/docker'}))
        self.run_runner('--target', 'guest', '--docker', success=False)
        self.assertFalse(self.mutations())
        self.run_runner('--target', 'guest', '--docker', '--restart-docker')
        self.assertEqual(json.loads(config.read_text())['data-root'], '/srv/docker')
        self.assertEqual(self.state()['state'], 'native-ready')
        self.run_runner('--target', 'guest', '--docker', '--restart-docker')
        self.assertEqual((self.root / 'restarts').read_text(), '1')
        self.run_runner('--target', 'guest', '--docker', '--check')

    def test_docker_rootless_and_restart_failure(self):
        self.guest()
        self.run_runner('--target', 'guest', '--docker', '--restart-docker', success=False, ROOTLESS='1')
        self.assertFalse(self.mutations())
        self.run_runner('--target', 'guest', '--docker', '--restart-docker', success=False, RESTART_FAIL='1')
        self.assertFalse((self.root / 'etc/docker/daemon.json').exists())

    def test_recovery_refuses_foreign_and_mixed_state(self):
        state = self.root / 'etc/ansible/proxmox/gpu-passthrough/host.state'
        self.run_runner('--restore-native', '--yes', success=False)
        state.parent.mkdir(parents=True, exist_ok=True)
        state.write_text(json.dumps({'format': 4, 'gpu_function_records': [{'vendor_id': '0x1002'}]}))
        self.run_runner('--restore-native', '--yes', success=False)
        self.assertFalse(self.mutations())

    def test_passthrough_delegation_uses_existing_runner(self):
        delegate = self.root / 'delegate.sh'
        delegate.write_text('printf "%s\\n" "$@" > "${PROXMOX_NVIDIA_ROOT}/delegate.args"\n')
        env = dict(self.env, PROXMOX_NVIDIA_SOURCE_ONLY='1')
        script = 'source "$1"; TMP_ROOT="${PROXMOX_NVIDIA_ROOT}/scratch"; mkdir -p "$TMP_ROOT"; PASSTHROUGH_RUNNER="$2"; passthrough.runner() { :; }; parse --blacklist --yes --allow-host-display-loss; ownership'
        p = subprocess.run(['bash', '-c', script, 'bash', str(self.runner), str(delegate)], env=env, capture_output=True, text=True)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        args = (self.root / 'delegate.args').read_text().splitlines()
        self.assertEqual(args[:2], ['--action', 'prepare'])
        self.assertIn('--blacklist-nvidia', args)
        self.assertNotIn('--reboot', args)


if __name__ == '__main__':
    unittest.main(verbosity=2)
