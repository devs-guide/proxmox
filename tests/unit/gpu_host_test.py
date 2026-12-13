#!/usr/bin/env python3
"""Exercise shipped discovery, dependency, and native monitoring entrypoints."""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

if sys.platform != 'linux' or os.environ.get('GITHUB_ACTIONS') != 'true' or sys.version_info[:2] != (3, 13):
    raise SystemExit('GPU host fixtures require pinned Linux GitHub Actions / Python 3.13')

ROOT = Path(__file__).resolve().parents[2]
STUB = r'''#!/usr/bin/env python3
import json, os, pathlib, shutil, sys
root=pathlib.Path(os.environ['PROXMOX_GPU_ROOT'])
name=pathlib.Path(sys.argv[0]).name
args=sys.argv[1:]
with (root/'commands').open('a') as out: out.write(json.dumps([name]+args)+'\n')
def env(key, default=''): return os.environ.get('FAKE_'+key,default)
def packages(): return json.loads((root/'packages.json').read_text())
def put(path,value):
    path.parent.mkdir(parents=True,exist_ok=True); path.write_text(value)
def bind(module):
    for device in (root/'sys/bus/pci/devices').iterdir():
        if (device/'vendor').read_text().strip() not in ('0x8086','0x1002'): continue
        if (device/'driver').is_symlink(): continue
        (device/'driver').symlink_to(root/'sys/bus/pci/drivers'/module)
        (device/'drm/renderD128').mkdir(parents=True,exist_ok=True)
        node=root/'dev/dri/renderD128';node.parent.mkdir(parents=True,exist_ok=True)
        if not node.exists(): node.symlink_to('/dev/null')
if name=='id': print('0')
elif name=='uname': print(env('KERNEL','7.0.14-33-pve'))
elif name=='hostname': print('fixture-host')
elif name=='pveversion': print(env('PVE','pve-manager/9.3.1/fixture'))
elif name=='dpkg': print('amd64')
elif name=='systemd-detect-virt': print(env('VIRT','none'))
elif name=='dpkg-query':
    if '-S' in args: print('proxmox-kernel-'+env('KERNEL','7.0.14-33-pve')+': '+args[-1])
    elif 'binary:Package' in args[-1]:
        print('\n'.join(p+'\tinstalled\t'+v for p,v in packages().items()))
    else:
        value=packages().get(args[-1])
        if value is None: sys.exit(1)
        print('installed' if 'Status-Status' in args[-2] else ('ii ' if 'Status-Abbrev' in args[-2] else value))
elif name=='apt-cache':
    print('  Candidate: '+('(none)' if env('NO_CANDIDATE')==args[-1] else '1.0'))
    if env('POLICY_STREAM'): sys.stdout.write('x'*1048576+'\n')
    if env('POLICY_FAIL'): sys.exit(37)
elif name=='apt-get':
    if '-s' in args: print(env('APT_PLAN'))
    elif env('APT_FAIL'): sys.exit(12)
    elif 'install' in args:
        data=packages()
        for value in args[args.index('install')+1:]:
            if value.startswith('-'): continue
            package,_,version=value.partition('=')
            if package==env('SKIP_PACKAGE'): continue
            data[package]=version or '1.0'
            if package=='pve-firmware' and env('FIRMWARE_PATH') and not env('SKIP_FIRMWARE'):
                put(root/'lib/firmware'/env('FIRMWARE_PATH'),'fixture firmware')
            if package.startswith('proxmox-headers-'): put(root/'lib/modules'/env('KERNEL','7.0.14-33-pve')/'build/Makefile','# headers')
            if package=='dkms' and not env('NO_DKMS_EXECUTABLE'):
                shutil.copyfile(root/'bin/dkms.template',root/'bin/dkms');(root/'bin/dkms').chmod(0o755)
        (root/'packages.json').write_text(json.dumps(data))
elif name=='dkms': print('')
elif name=='modprobe':
    if '--showconfig' in args: print(env('MODCONFIG'))
    elif '--resolve-alias' in args: print(env('ALIAS','i915'))
    elif env('MODPROBE_FAIL'): sys.exit(1)
    else: bind(args[-1])
elif name=='modinfo':
    if env('MISSING_MODULE') and not (root/'module-fixed').exists(): sys.exit(1)
    print('/lib/modules/fixture/'+args[-1]+'.ko')
elif name=='depmod': put(root/'module-fixed','yes')
elif name=='journalctl': print(env('JOURNAL'))
elif name in ('update-initramfs','udevadm'): pass
elif name=='nvidia-smi':
    if env('SMI_FAIL'): sys.exit(1)
    if 'compute_cap' in ' '.join(args): print(env('CAPS'))
    else: print(env('NVML'))
elif name=='lspci': print(args[-1]+' Fixture device')
elif name=='nvtop': print('fixture nvtop')
elif name=='curl':
    destination=pathlib.Path(args[args.index('-o')+1]);url=next(a for a in args if a.startswith('https://'))
    relative=url.split('/proxmox/',1)[1]
    shutil.copyfile(pathlib.Path(os.environ['FIXTURE_REPO'])/relative,destination)
else: sys.exit('Unknown fixture command: '+name)
'''


class HostTests(unittest.TestCase):
    def setUp(self):
        self.temporary=tempfile.TemporaryDirectory(prefix='gpu-host-')
        self.addCleanup(self.temporary.cleanup)
        self.root=Path(self.temporary.name)
        self.bin=self.root/'bin';self.bin.mkdir()
        for name in ('id','uname','hostname','pveversion','dpkg','dpkg-query','systemd-detect-virt',
                     'apt-cache','apt-get','modprobe','modinfo','depmod','update-initramfs',
                     'udevadm','journalctl','nvidia-smi','lspci','nvtop','curl'):
            path=self.bin/name;path.write_text(STUB);path.chmod(0o755)
        (self.bin/'dkms.template').write_text(STUB)
        (self.root/'etc').mkdir()
        (self.root/'etc/os-release').write_text('ID=debian\nVERSION_ID="13"\nVERSION_CODENAME=trixie\n')
        (self.root/'packages.json').write_text(json.dumps({name:'1.0' for name in ('python3','jq','curl','ca-certificates','kmod','pciutils','nvtop')}))
        self.environment=dict(os.environ,PROXMOX_GPU_ROOT=str(self.root),FIXTURE_REPO=str(ROOT),
                              PATH=str(self.bin)+os.pathsep+os.environ['PATH'])

    def gpu(self,bdf='0000:21:00.0',vendor='0x8086',device='0x1234',driver='unbound'):
        path=self.root/'sys/bus/pci/devices'/bdf;path.mkdir(parents=True,exist_ok=True)
        for name,value in {'vendor':vendor,'device':device,'class':'0x030000','subsystem_vendor':'0x0000',
                           'subsystem_device':'0x0000','modalias':'pci:fixture'}.items():
            (path/name).write_text(value+'\n')
        if (path/'driver').is_symlink(): (path/'driver').unlink()
        if driver!='unbound': (path/'driver').symlink_to(self.root/'sys/bus/pci/drivers'/driver)
        return path

    def call(self,entry,*args,code=0,streamed=False,**extra):
        script=ROOT/'setup/gpu'/(entry+'.sh')
        command=['bash','-s','--',*args] if streamed else ['bash',str(script),*args]
        result=subprocess.run(command,input=script.read_text() if streamed else None,
                              env=dict(self.environment,**{'FAKE_'+k:v for k,v in extra.items()}),
                              text=True,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        self.assertEqual(result.returncode,code,result.stdout+'\n'+result.stderr)
        return result

    def commands(self):
        file=self.root/'commands'
        return [json.loads(line) for line in file.read_text().splitlines()] if file.exists() else []

    def mutations(self):
        return [c for c in self.commands() if c[0] in ('apt-get','modprobe','depmod','update-initramfs')
                and '-s' not in c and '--showconfig' not in c and '--resolve-alias' not in c]

    def test_inventory_shared_discovery_sorted_mixed_and_unknown(self):
        self.gpu('0000:ff:00.0','0x10de','0x1c30','nouveau')
        self.gpu('0000:21:00.0','0x8086')
        self.gpu('0000:12:00.0','0x1002',driver='vfio-pci')
        self.gpu('0000:13:00.0','0xffff')
        result=self.call('inventory','--stdout',streamed=True)
        facts=json.loads(result.stdout)
        self.assertEqual(facts['schema_version'],1)
        self.assertEqual([d['bdf'] for d in facts['devices']],sorted(d['bdf'] for d in facts['devices']))
        self.assertEqual({d['vendor'] for d in facts['devices']},{'nvidia','intel','amd','unknown'})
        self.assertFalse(facts['devices'][0]['assignment']['eligible_for_host'])
        self.assertIsNone(facts['devices'][-1]['architecture'])
        self.assertEqual(facts['devices'][-1]['model'],'Quadro P2000')
        self.assertFalse((self.root/'var').exists())
        self.assertFalse(self.mutations())

    def test_inventory_saves_valid_empty_snapshot_and_custom_output(self):
        (self.root/'sys/bus/pci/devices').mkdir(parents=True)
        self.call('inventory')
        self.assertEqual(json.loads((self.root/'var/lib/proxmox-gpu/inventory.json').read_text())['devices'],[])
        destination=self.root/'custom.json'
        self.call('inventory','--output',str(destination))
        self.assertTrue(destination.exists())

    def test_exact_vm_assignment_and_multifunction_inventory(self):
        self.gpu('0000:21:00.0')
        self.gpu('0000:21:00.1',vendor='0x8086')
        path=self.root/'etc/pve/qemu-server';path.mkdir(parents=True)
        (path/'101.conf').write_text('hostpci0: 0000:21:00.0,pcie=1\n')
        facts=json.loads(self.call('inventory','--stdout').stdout)
        self.assertFalse(facts['devices'][0]['assignment']['eligible_for_host'])
        self.assertEqual(facts['devices'][0]['assignment']['vm_assignments'][0]['vmid'],101)

    def test_assignment_fields_whitespace_comments_and_exact_domains(self):
        self.gpu()
        directory=self.root/'etc/pve/qemu-server';directory.mkdir(parents=True)
        cases=[('hostpci0:0000:21:00.0,pcie=1\n',True),
               ('hostpci1:\t21:00.0,pcie=1\r\n',True),
               ('  hostpci2 :  0000:21:00,pcie=1\n',True),
               ('hostpci3: 0000:11:00.0;0000:21:00.1,pcie=1\n',True),
               ('# hostpci0: 0000:21:00.0\n',False),
               ('hostpci0: 0001:21:00.0\n',False),
               ('description: hostpci0: 0000:21:00.0\n',False),
               ('hostpcin: 0000:21:00.0\n',False)]
        for text,assigned in cases:
            with self.subTest(text=text):
                (directory/'101.conf').write_bytes(text.encode())
                facts=json.loads(self.call('inventory','--stdout').stdout)
                assignments=facts['devices'][0]['assignment']['vm_assignments']
                self.assertEqual(bool(assignments),assigned)
                if assigned: self.assertEqual(assignments[0]['value'],text.rstrip('\n'))

    def test_native_profiles_do_not_require_dkms_or_headers(self):
        self.gpu()
        self.gpu('0000:32:00.0',vendor='0x1002')
        plan=json.loads(self.call('dependencies','--dry-run').stdout)
        names={p['name'] for p in plan['packages']}
        self.assertIn('pve-firmware',names)
        self.assertNotIn('dkms',names)
        self.assertFalse(any('headers' in name for name in names))
        self.assertFalse(self.mutations())
        self.assertFalse((self.root/'var').exists())

    def test_missing_dkms_install_verification_and_idempotence(self):
        self.gpu(vendor='0x10de',device='0x1c30',driver='nouveau')
        self.call('dependencies',streamed=True)
        self.assertTrue((self.bin/'dkms').exists())
        plan=json.loads((self.root/'var/lib/proxmox-gpu/dependencies.plan.json').read_text())
        self.assertIn('proxmox-headers-7.0.14-33-pve',{p['name'] for p in plan['packages']})
        (self.root/'commands').unlink()
        self.call('dependencies')
        self.assertFalse(self.mutations())

    def test_install_failure_and_incomplete_dkms_are_recorded(self):
        self.gpu(vendor='0x10de',device='0x1c30')
        result=self.call('dependencies',code=1,APT_FAIL='1')
        self.assertIn('exit=12',result.stderr)
        result=self.call('dependencies',code=1,SKIP_PACKAGE='dkms')
        self.assertIn('dkms is not installed',result.stderr)
        state=json.loads((self.root/'var/lib/proxmox-gpu/dependencies.result.json').read_text())
        self.assertEqual(state['state'],'failed')
        self.assertEqual(state['stage'],'prerequisites')

    def test_read_only_missing_dependencies_and_bad_candidates(self):
        self.gpu(vendor='0x10de')
        self.call('dependencies','--check',code=4)
        self.call('dependencies','--dry-run',code=1,NO_CANDIDATE='dkms')
        result=self.call('dependencies','--dry-run',code=1,POLICY_FAIL='1',POLICY_STREAM='1')
        self.assertIn('exit=37',result.stderr)
        self.assertFalse(self.mutations())
        self.assertFalse((self.root/'var').exists())

    def test_removals_driver_and_firmware_conflicts_refused(self):
        self.gpu()
        for plan in ('Remv proxmox-ve [9]','Inst libnvidia-ml1 (550 Debian)',
                     'Inst amdgpu-dkms (1 AMD)','Inst firmware-intel-graphics (1 Debian)',
                     'Inst linux-image-amd64 (1 Debian)'):
            with self.subTest(plan=plan): self.call('dependencies','--dry-run',code=1,APT_PLAN=plan)
        self.assertFalse(self.mutations())

    def test_compute_is_explicit_and_unsupported_pve_is_blocked(self):
        self.gpu(vendor='0x10de',device='0x1c30')
        facts=json.loads(self.call('inventory','--stdout',CAPS='00000000:21:00.0, 6.1').stdout)
        self.assertEqual(facts['devices'][0]['architecture'],'pascal')
        self.assertEqual(facts['devices'][0]['compute']['constraints']['cuda_max_major'],12)
        result=self.call('dependencies','--profile','cuda',code=4,CAPS='00000000:21:00.0, 6.1')
        self.assertIn('No reviewed cuda installation',result.stderr)
        self.assertFalse(self.mutations())

    def test_compute_catalog_enforces_architecture_and_driver_before_pinned_userspace(self):
        self.gpu(vendor='0x10de',device='0x1c30',driver='nvidia')
        directory=self.root/'dev';directory.mkdir()
        for name in ('nvidiactl','nvidia0'): (directory/name).symlink_to('/dev/null')
        spec=importlib.util.spec_from_file_location('production_gpu_host',ROOT/'cli/gpu/host.py')
        module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
        environment=dict(self.environment,FAKE_NVML='00000000:21:00.0, 580.196.11, 0',FAKE_CAPS='00000000:21:00.0, 6.1')
        with mock.patch.dict(os.environ,environment):
            host=module.Host(ROOT);host.inventory()
            # This fixture entry tests resolver policy, not a supported PVE combination.
            entry={'profile':'cuda','debian_codename':'trixie','kernels':[host.kernel],
                   'architectures':['pascal'],'minimum_driver':'580.0',
                   'version':'13.0.2','packages':['cuda-toolkit-13-0=1.0']}
            host.catalog['compute_installations']=[entry]
            with self.assertRaises(module.Failure): host.dependency_plan('nvidia','cuda',nvidia_build=False)
            entry.update(version='12.9.1',packages=['cuda-toolkit-12-9=1.0'],minimum_driver='590.0')
            with self.assertRaises(module.Failure): host.dependency_plan('nvidia','cuda',nvidia_build=False)
            entry['minimum_driver']='580.0'
            host.dependencies('nvidia','cuda',nvidia_build=False)
        installed=json.loads((self.root/'packages.json').read_text())
        self.assertEqual(installed['cuda-toolkit-12-9'],'1.0')
        self.assertNotIn('nvidia-driver',installed)

    def test_intel_prepare_native_driver_then_read_only_check(self):
        self.gpu()
        self.call('intel',streamed=True)
        self.assertEqual(json.loads((self.root/'var/lib/proxmox-gpu/result.json').read_text())['state'],'native-ready')
        (self.root/'commands').unlink()
        self.call('intel','--check')
        self.assertFalse(self.mutations())

    def test_intel_dry_run_and_ambiguous_module_leave_host_unchanged(self):
        self.gpu()
        self.call('intel','--dry-run')
        self.call('intel','--dry-run',code=4,ALIAS='i915 xe')
        self.assertFalse(self.mutations())
        self.assertFalse((self.root/'var').exists())

    def test_structured_amd_reuses_repair_and_preserves_assigned_device(self):
        path=self.gpu(vendor='0x1002')
        sensors=path/'hwmon/hwmon0';sensors.mkdir(parents=True)
        (sensors/'temp1_input').write_text('55000')
        (sensors/'temp1_label').write_text('edge')
        self.gpu('0000:32:00.0',vendor='0x1002',driver='vfio-pci')
        state=self.root/'etc/ansible/proxmox/gpu-passthrough/host.state'
        state.parent.mkdir(parents=True);state.write_text('{"format":4,"fixture":"preserve"}')
        self.call('amd',streamed=True)
        self.assertEqual(state.read_text(),'{"format":4,"fixture":"preserve"}')
        self.assertEqual((self.root/'sys/bus/pci/devices/0000:32:00.0/driver').resolve().name,'vfio-pci')
        facts=json.loads((self.root/'var/lib/proxmox-gpu/inventory.json').read_text())
        self.assertEqual(facts['devices'][0]['monitoring']['status'],'available')

    def test_intel_repairs_only_running_kernel_package(self):
        self.gpu()
        self.call('intel',MISSING_MODULE='1')
        installs=[c for c in self.commands() if c[0]=='apt-get' and '--reinstall' in c and '-s' not in c]
        self.assertEqual(installs,[['apt-get','-y','--no-install-recommends','install','--reinstall','proxmox-kernel-7.0.14-33-pve']])

    def test_intel_repairs_missing_blob_even_when_pve_firmware_is_installed(self):
        self.gpu()
        # Preinstalled package, missing file: package presence alone is insufficient.
        data=json.loads((self.root/'packages.json').read_text());data['pve-firmware']='1.0'
        (self.root/'packages.json').write_text(json.dumps(data))
        self.call('intel',JOURNAL='i915 Direct firmware load for i915/fixture.bin failed with error -2',
                  FIRMWARE_PATH='i915/fixture.bin')
        self.assertTrue((self.root/'lib/firmware/i915/fixture.bin').exists())
        self.assertTrue(any(c[0]=='apt-get' and '--reinstall' in c and 'pve-firmware' in c and '-s' not in c for c in self.commands()))

    def test_intel_missing_blob_dry_run_and_unsatisfied_repair(self):
        self.gpu()
        journal='i915 Direct firmware load for i915/fixture.bin failed with error -2'
        self.call('intel','--dry-run',JOURNAL=journal)
        self.assertFalse(self.mutations())
        self.call('intel',code=4,JOURNAL=journal,SKIP_FIRMWARE='1')
        self.assertFalse(any('firmware-intel-graphics' in c for c in self.commands()))

    def test_native_ownership_guard_blocks_blacklist_and_override(self):
        path=self.gpu()
        self.call('intel',code=1,MODCONFIG='blacklist i915')
        (path/'driver_override').write_text('vfio-pci')
        self.call('intel',code=1)
        self.assertFalse(self.mutations())

    def test_lock_contention_fails_before_packages_or_facts(self):
        self.gpu()
        path=self.root/'run/lock/proxmox-gpu.lock';path.parent.mkdir(parents=True)
        with path.open('w') as stream:
            fcntl.flock(stream,fcntl.LOCK_EX|fcntl.LOCK_NB)
            self.call('dependencies',code=1)
        self.assertFalse(self.mutations())
        self.assertFalse((self.root/'var').exists())

    def test_container_is_rejected_before_mutation(self):
        self.gpu()
        self.call('dependencies',code=1,VIRT='lxc')
        self.assertFalse(self.mutations())
        self.assertFalse((self.root/'var').exists())


if __name__=='__main__': unittest.main()
