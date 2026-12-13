#!/usr/bin/env python3
"""Native PVE GPU facts, dependency resolution, and monitoring orchestration.

PCI discovery is the same shipped Bash implementation used by passthrough.
Saved JSON is evidence, never executable installation input.
"""
import argparse
from contextlib import contextmanager
import datetime
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile


VENDORS = {'0x10de': 'nvidia', '0x8086': 'intel', '0x1002': 'amd'}
BASE = ['ca-certificates', 'curl', 'jq', 'pciutils', 'kmod', 'nvtop']
NVIDIA_BUILD = ['build-essential', 'dkms', 'pkg-config', 'libglvnd-dev']
SOFTWARE = BASE + NVIDIA_BUILD + ['pve-firmware', 'nvidia-smi', 'libnvidia-ml1',
                                'nvidia-kernel-dkms', 'rocm', 'cuda-toolkit']


class Failure(Exception):
    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


def log(message):
    print('[setup.gpu] ' + message, file=sys.stderr, flush=True)


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat().replace('+00:00', 'Z')


def read(path, default=''):
    try:
        return path.read_text().strip()
    except OSError:
        return default


def run(args, required=True, **kwargs):
    try:
        result = subprocess.run(args, text=True, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, **kwargs)
    except OSError as error:
        if required:
            raise Failure(f'{args[0]}: {error}') from error
        return ''
    if result.returncode and required:
        raise Failure(f'{shlex.join(args)} failed (exit={result.returncode}): '
                      f'{result.stderr.strip() or result.stdout.strip()}')
    return result.stdout.strip() if result.returncode == 0 else ''


def character_device(path):
    try:
        return stat.S_ISCHR(path.stat().st_mode)
    except OSError:
        return False


def atomic_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    if path.is_symlink():
        raise Failure(f'Refusing symlink state file: {path}')
    fd, temporary = tempfile.mkstemp(prefix='.' + path.name + '.', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(value, stream, indent=2, sort_keys=True)
            stream.write('\n')
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o644)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


class Host:
    def __init__(self, support=None):
        prefix = os.environ.get('PROXMOX_GPU_ROOT', os.environ.get('PROXMOX_NVIDIA_ROOT', ''))
        self.root = Path(prefix or '/')
        self.support = Path(support or Path(__file__).resolve().parents[2])
        self.state = self.root / 'var/lib/proxmox-gpu'
        self.kernel = ''
        self.stage = 'discovery'
        self.plan = None
        self.changed = False
        self.snapshot = None
        self.versions = None
        self.catalog = json.loads((self.support / 'setup/gpu/profiles.catalog.json').read_text())
        if self.catalog.get('schema_version') != 1:
            raise Failure('Unsupported GPU profile catalog')

    def platform(self):
        release = {}
        for line in read(self.root / 'etc/os-release').splitlines():
            if '=' in line and not line.startswith('#'):
                key, value = line.split('=', 1)
                tokens = shlex.split(value)
                release[key] = tokens[0] if tokens else ''
        pve = run(['pveversion'])
        self.kernel = run(['uname', '-r'])
        if release.get('ID') != 'debian' or release.get('VERSION_CODENAME') != 'trixie':
            raise Failure('Native GPU setup requires Debian 13/Trixie')
        if not pve.startswith('pve-manager/9.') or not self.kernel.endswith('-pve'):
            raise Failure('Native GPU setup requires PVE 9 and its running PVE kernel')
        if run(['dpkg', '--print-architecture']) != 'amd64':
            raise Failure('Native GPU setup currently supports amd64')
        for flag in ['--container', '--vm']:
            # systemd-detect-virt returns 1 when the answer is "none".
            result = subprocess.run(['systemd-detect-virt', flag], text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if result.stdout.strip() != 'none' or result.returncode not in (0, 1):
                raise Failure('Run on the direct Proxmox host, outside containers and VMs')
        return {'hostname': read(self.root / 'etc/hostname') or run(['hostname']),
                'pve_version': pve, 'debian_version': release.get('VERSION_ID'),
                'debian_codename': release['VERSION_CODENAME'],
                'architecture': 'amd64', 'kernel': self.kernel}

    @contextmanager
    def lock(self):
        if run(['id', '-u']) != '0':
            raise Failure('Run mutating GPU setup from a root shell')
        path = self.root / 'run/lock/proxmox-gpu.lock'
        path.parent.mkdir(parents=True, exist_ok=True)
        # The NVIDIA parent keeps descriptor 7 locked across its complete build.
        inherited = os.environ.get('PROXMOX_GPU_LOCK_FD')
        if inherited:
            try:
                actual = os.fstat(int(inherited))
                expected = path.stat()
                if (actual.st_dev, actual.st_ino) != (expected.st_dev, expected.st_ino):
                    raise ValueError('lock descriptor identity differs')
            except (ValueError, OSError) as error:
                raise Failure(f'Invalid inherited GPU lock: {error}') from error
            yield
            return
        with path.open('a') as stream:
            try:
                fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError as error:
                raise Failure('Another GPU setup/dependency mutation is active') from error
            # Keep the established passthrough transaction lock as well.
            other = self.root / 'etc/ansible/proxmox/gpu-passthrough/feature.lock'
            other.parent.mkdir(parents=True, exist_ok=True)
            with other.open('a') as transaction:
                try:
                    fcntl.flock(transaction, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError as error:
                    raise Failure('A GPU passthrough mutation is active') from error
                yield

    def package_version(self, package):
        if self.versions is not None and package in self.versions:
            return self.versions[package]
        status = run(['dpkg-query', '-W', '-f=${db:Status-Status}', package], required=False)
        if status != 'installed':
            return None
        return run(['dpkg-query', '-W', '-f=${Version}', package], required=False) or None

    def load_software(self):
        names = list(dict.fromkeys(SOFTWARE + ['libdrm2', 'libdrm-amdgpu1', 'proxmox-headers-' + self.kernel]))
        # Query installed packages once: absent names make dpkg-query return 1,
        # so do not request absent packages as arguments and discard partial output.
        rows = run(['dpkg-query', '-W', '-f=${binary:Package}\t${db:Status-Status}\t${Version}\n'])
        self.versions = dict.fromkeys(names)
        for row in rows.splitlines():
            fields = row.split('\t')
            if len(fields) == 3 and fields[1] == 'installed':
                name = fields[0].partition(':')[0]
                if name in self.versions:
                    self.versions[name] = fields[2] or None
        return {name: self.versions[name] for name in names}

    def inventory(self):
        platform = self.platform()
        environment = dict(os.environ, PROXMOX_GPU_SYSFS_ROOT=str(self.root / 'sys'),
                           PROXMOX_GPU_PVE_ROOT=str(self.root / 'etc/pve'))
        raw = json.loads(run(['bash', str(self.support / 'cli/gpu/discovery.sh')], env=environment))
        metadata = json.loads((self.support / 'setup/gpu/nvidia.supported-gpus.json').read_text())
        chips = {}
        for chip in metadata['chips']:
            chips.setdefault(chip['devid'].lower(), []).append(chip)
        nvml = {}
        caps = {}
        if shutil.which('nvidia-smi'):
            rows = run(['nvidia-smi', '--query-gpu=pci.bus_id,driver_version,minor_number',
                        '--format=csv,noheader,nounits'], required=False)
            for line in rows.splitlines():
                fields = [v.strip() for v in line.split(',')]
                if len(fields) >= 3:
                    nvml[fields[0].lower()[-12:]] = fields[1:3]
            rows = run(['nvidia-smi', '--query-gpu=pci.bus_id,compute_cap',
                        '--format=csv,noheader,nounits'], required=False)
            for line in rows.splitlines():
                fields = [v.strip() for v in line.split(',')]
                if len(fields) == 2 and re.fullmatch(r'\d+\.\d+', fields[1]):
                    caps[fields[0].lower()[-12:]] = fields[1]
        software = self.load_software()
        devices = []
        for group in raw['gpus']:
            for function in group['functions']:
                if function['bdf'] not in group['display_bdfs']:
                    continue
                bdf = function['bdf']
                vendor = VENDORS.get(function['vendor_id'], 'unknown')
                binding = function['driver']
                assigned = binding == 'vfio-pci' or bool(group['vm_assignments'])
                base = self.root / 'sys/bus/pci/devices' / bdf
                model = None
                if vendor == 'nvidia':
                    matched = [chip for chip in chips.get(function['device_id'].lower(), [])
                               if (chip.get('subvendorid') or function['subsystem_vendor_id'] or '').lower() == (function['subsystem_vendor_id'] or '').lower()
                               and (chip.get('subdevid') or function['subsystem_device_id'] or '').lower() == (function['subsystem_device_id'] or '').lower()]
                    matched.sort(key=lambda chip: ('subvendorid' in chip, 'subdevid' in chip))
                    if matched:
                        model = matched[-1]['name']
                if model is None and shutil.which('lspci'):
                    text = run(['lspci', '-D', '-s', bdf], required=False)
                    model = text.partition(' ')[2] or None
                nodes = []
                drm = base / 'drm'
                if drm.is_dir():
                    for node in sorted(drm.iterdir()):
                        if re.fullmatch(r'(card\d+|renderD\d+)', node.name):
                            path = self.root / 'dev/dri' / node.name
                            nodes.append({'path': '/dev/dri/' + node.name,
                                          'character_device': character_device(path),
                                          'readable': os.access(path, os.R_OK)})
                if vendor == 'nvidia' and bdf in nvml:
                    minor = nvml[bdf][1]
                    if minor.isdigit():
                        for name in ['nvidiactl', 'nvidia' + minor]:
                            path = self.root / 'dev' / name
                            nodes.append({'path': '/dev/' + name,
                                          'character_device': character_device(path),
                                          'readable': os.access(path, os.R_OK)})
                ready = False
                reason = 'No supported native driver and accessible monitoring device'
                if vendor == 'nvidia':
                    ready = (binding == 'nvidia' and bdf in nvml and len(nodes) >= 2
                             and all(n['character_device'] and n['readable'] for n in nodes))
                elif vendor in ('amd', 'intel'):
                    expected = ['amdgpu'] if vendor == 'amd' else ['i915', 'xe']
                    ready = binding in expected and any(n['character_device'] and n['readable'] for n in nodes)
                if ready:
                    reason = 'Native monitoring interface is accessible; verify nvtop interactively'
                if assigned:
                    reason = 'Excluded from host setup: VFIO binding or VM assignment exists'
                elif ready and not shutil.which('nvtop'):
                    reason = 'Native monitoring interface is accessible, but nvtop is missing'
                capability = caps.get(bdf)
                architecture = self.catalog['nvidia_architectures'].get(capability) if vendor == 'nvidia' else None
                architecture_source = 'nvidia-smi compute_cap' if architecture else None
                # AMD publishes a GPU target when its native compute topology exists.
                if vendor == 'amd':
                    for topology in sorted((self.root / 'sys/class/kfd/kfd/topology/nodes').glob('*')):
                        properties = dict(line.split(maxsplit=1) for line in read(topology / 'properties').splitlines() if len(line.split()) == 2)
                        # location_id is PCI bus/device/function, domain is separate.
                        location = int(bdf[5:7], 16) << 8 | int(bdf[8:10], 16) << 3 | int(bdf[11], 16)
                        if properties.get('location_id') == str(location) and properties.get('domain', '0') == str(int(bdf[:4], 16)):
                            target = properties.get('gfx_target_version')
                            if target and target.isdigit() and int(target):
                                number = int(target)
                                architecture = f'gfx{number // 10000}{number // 100 % 100:x}{number % 100:x}'
                                architecture_source = 'kernel KFD topology'
                compute = {'profile': {'nvidia': 'cuda', 'amd': 'rocm'}.get(vendor),
                           'architecture': architecture, 'compute_capability': capability,
                           'status': 'requires-profile-validation',
                           'reason': 'Compute installation requires an explicit profile and reviewed host/GPU/kernel catalog match',
                           'constraints': self.catalog.get('compute_constraints', {}).get(architecture, {})}
                devices.append({**function, 'vendor': vendor, 'model': model,
                                'architecture': architecture, 'architecture_source': architecture_source,
                                'architecture_unknown_reason': None if architecture else 'No authoritative architecture probe available',
                                'assignment': {'eligible_for_host': not assigned and vendor != 'unknown',
                                               'vm_assignments': group['vm_assignments']},
                                'device_nodes': nodes,
                                'nvml_driver_version': nvml[bdf][0] if bdf in nvml else None,
                                'driver_ready': binding in {'nvidia': ['nvidia'], 'intel': ['i915', 'xe'], 'amd': ['amdgpu']}.get(vendor, []) and not assigned,
                                'monitoring': {'status': 'assigned-elsewhere' if assigned else ('available' if ready and shutil.which('nvtop') else 'unavailable'),
                                               'reason': reason, 'interface_ready': ready and not assigned,
                                               'nvtop_installed': bool(shutil.which('nvtop'))},
                                'compute': compute})
        self.snapshot = {'schema_version': 1, 'observed_at': now(), 'host': platform,
                         'devices': sorted(devices, key=lambda item: item['bdf']),
                         'software': software, 'catalog_schema_version': self.catalog['schema_version']}
        return self.snapshot

    def selected(self, vendor):
        if self.snapshot is None:
            self.inventory()
        devices = [d for d in self.snapshot['devices'] if vendor == 'all' or d['vendor'] == vendor]
        return [d for d in devices if d['assignment']['eligible_for_host']]

    def candidate(self, package):
        text = run(['apt-cache', 'policy', package])
        for line in text.splitlines():
            fields = line.split()
            if fields and fields[0] == 'Candidate:':
                if len(fields) > 1 and fields[1] != '(none)':
                    return fields[1]
                break
        raise Failure(f'No APT candidate for {package}; repositories were not changed')

    def dependency_plan(self, vendor='all', profile='monitor', tools_only=False, nvidia_build=True):
        self.stage = 'package-planning'
        devices = self.selected(vendor)
        if not devices and not tools_only:
            raise Failure(f'No eligible {vendor} GPU is available for host setup', 4)
        wanted = ({'nvtop': 'monitoring application only'} if tools_only else
                  {package: 'shared monitoring' for package in BASE})
        vendors = {d['vendor'] for d in devices}
        if not tools_only:
            if 'nvidia' in vendors and nvidia_build:
                wanted.update({p: 'NVIDIA out-of-tree driver build' for p in NVIDIA_BUILD})
                wanted['proxmox-headers-' + self.kernel] = 'headers for the running PVE kernel'
            if vendors & {'intel', 'amd'}:
                wanted['pve-firmware'] = 'native Intel/AMD firmware'
                for name in ['libdrm2'] + (['libdrm-amdgpu1'] if 'amd' in vendors else []):
                    wanted[name] = 'nvtop DRM backend'
        compute = None
        if profile != 'monitor':
            expected = 'nvidia' if profile == 'cuda' else 'amd'
            target = [d for d in devices if d['vendor'] == expected]
            if not target or vendor not in ('all', expected):
                raise Failure(f'{profile} requires an eligible {expected} GPU', 4)
            for entry in self.catalog['compute_installations']:
                if (entry['profile'] == profile and entry['debian_codename'] == 'trixie'
                    and self.kernel in entry['kernels']
                    and all(d['architecture'] in entry['architectures'] and d['driver_ready'] for d in target)):
                    if profile == 'cuda':
                        minimum = tuple(map(int, entry['minimum_driver'].split('.')))
                        if any(not d['nvml_driver_version'] or not re.fullmatch(r'\d+(\.\d+)+', d['nvml_driver_version'])
                               or tuple(map(int, d['nvml_driver_version'].split('.'))) < minimum for d in target):
                            continue
                    maximums = [d['compute']['constraints'].get('cuda_max_major', 999) for d in target]
                    if profile == 'cuda' and int(entry['version'].split('.')[0]) > min(maximums):
                        continue
                    if compute is None or tuple(map(int, entry['version'].split('.'))) > tuple(map(int, compute['version'].split('.'))):
                        compute = entry
            if compute is None:
                names = ', '.join(d['architecture'] or d['bdf'] + ' architecture unknown' for d in target)
                raise Failure(f'No reviewed {profile} installation matches {names}, Debian trixie and kernel {self.kernel}. '
                              'Monitoring remains a separate supported profile; no compute packages or repositories were changed', 4)
            # Only reviewed package names/versions are accepted, never shell commands.
            for spec in compute['packages']:
                if not re.fullmatch(r'[a-z0-9][a-z0-9+.-]*=[A-Za-z0-9.+:~_-]+', spec):
                    raise Failure('Invalid pinned compute package specification')
                wanted[spec] = profile + ' userspace toolkit (driver preserved)'
        packages = []
        for spec, reason in sorted(wanted.items()):
            package, _, pinned = spec.partition('=')
            version = self.package_version(package)
            needed = not version or bool(pinned and version != pinned)
            candidate = self.candidate(package) if needed else version
            if pinned and needed and candidate != pinned:
                raise Failure(f'Reviewed version {spec} is unavailable from configured repositories')
            packages.append({'name': package, 'spec': spec, 'installed_version': version,
                             'candidate': candidate, 'action': 'install' if needed else 'none', 'reason': reason})
        self.plan = {'schema_version': 1, 'observed_at': now(), 'host': self.snapshot['host'],
                     'vendor': vendor, 'profile': profile, 'tools_only': tools_only,
                     'selected_bdfs': [d['bdf'] for d in devices], 'packages': packages,
                     'compute': compute, 'would_change': any(p['action'] == 'install' for p in packages)}
        return self.plan

    def simulate(self, specs, reinstall=False):
        if not specs:
            return
        args = ['apt-get', '-s', '--no-install-recommends', 'install']
        if reinstall:
            args += ['--reinstall']
        log('Checking APT installation plan: ' + ' '.join(specs))
        text = run(args + specs)
        for line in text.splitlines():
            fields = line.split()
            if not fields:
                continue
            if fields[0] in ('Remv', 'Purg'):
                raise Failure('APT proposes removals; refusing installation: ' + line)
            if fields[0] != 'Inst' or len(fields) < 2:
                continue
            package = fields[1].partition(':')[0]
            if (package.startswith(('nvidia-', 'libnvidia-', 'libcuda', 'cuda-drivers', 'amdgpu-dkms'))
                or package == 'cuda' or package in ('firmware-amd-graphics', 'firmware-intel-graphics')):
                raise Failure('APT would introduce conflicting driver/firmware components: ' + package)
            if package.startswith(('linux-image-', 'linux-headers-', 'proxmox-kernel-', 'proxmox-headers-')) and package not in [s.partition('=')[0] for s in specs]:
                raise Failure('APT would introduce an unrequested kernel/header package: ' + package)

    def dependencies(self, vendor='all', profile='monitor', dry_run=False, check=False,
                     tools_only=False, nvidia_build=True):
        plan = self.dependency_plan(vendor, profile, tools_only, nvidia_build)
        needed = [p['spec'] for p in plan['packages'] if p['action'] == 'install']
        self.simulate(needed)
        if dry_run or check:
            if check and needed:
                raise Failure('Missing GPU prerequisites: ' + ', '.join(needed), 4)
            return plan
        atomic_json(self.state / 'inventory.json', self.snapshot)
        atomic_json(self.state / 'dependencies.plan.json', plan)
        self.stage = 'prerequisites'
        if needed:
            log('Installing GPU prerequisites: ' + ' '.join(needed))
            environment = dict(os.environ, DEBIAN_FRONTEND='noninteractive')
            output = run(['apt-get', '-y', '--no-install-recommends', 'install'] + needed, env=environment)
            if output:
                log(output)
            self.changed = True
            self.load_software()
        for package in plan['packages']:
            version = self.package_version(package['name'])
            pinned = package['spec'].partition('=')[2]
            if version is None or (pinned and version != pinned):
                raise Failure(f"APT completed but {package['name']} is not installed at the required version")
        if any(p['name'] == 'dkms' for p in plan['packages']) and not shutil.which('dkms'):
            raise Failure('APT completed but the dkms executable is still missing')
        if any(p['name'].startswith('proxmox-headers-') for p in plan['packages']):
            if not (self.root / 'lib/modules' / self.kernel / 'build/Makefile').is_file():
                raise Failure('Missing usable headers for the running PVE kernel: ' + self.kernel)
        atomic_json(self.state / 'dependencies.result.json', {
            'schema_version': 1, 'observed_at': now(), 'state': 'ready', 'stage': self.stage,
            'profile': profile, 'vendor': vendor, 'changed': self.changed,
            'kernel': self.kernel, 'error': None})
        return plan

    def guard_native(self, vendor):
        devices = self.selected(vendor)
        modules = ['amdgpu', 'radeon'] if vendor == 'amd' else ['i915', 'xe']
        configuration = run(['modprobe', '--showconfig'])
        tokens = read(self.root / 'proc/cmdline').split()
        ids = []
        for line in configuration.splitlines():
            fields = line.split()
            if len(fields) < 2:
                continue
            if fields[0] in ('blacklist', 'install') and fields[1] in modules:
                raise Failure('Native module suppression exists; reconcile its owning workflow first: ' + line)
            if fields[:2] in (['options', 'vfio-pci'], ['options', 'vfio_pci']):
                ids.extend(value[4:] for value in fields[2:] if value.startswith('ids='))
        for token in tokens:
            key, _, value = token.partition('=')
            if key in ('vfio-pci.ids', 'vfio_pci.ids'):
                ids.append(value)
            if key in ('module_blacklist', 'modprobe.blacklist', 'rd.driver.blacklist') and set(value.split(',')) & set(modules):
                raise Failure('Native module is suppressed on the kernel command line')
        blocked = {v.lower() for value in ids for v in value.split(',')}
        for device in devices:
            if device['driver'] not in modules + ['unbound']:
                raise Failure(f"{device['bdf']} has unexpected owner {device['driver']}")
            identity = device['vendor_id'][2:] + ':' + device['device_id'][2:]
            if any(v.split(':')[:2] == identity.split(':') for v in blocked):
                raise Failure('Persistent VFIO IDs cover ' + device['bdf'])
            override = read(self.root / 'sys/bus/pci/devices' / device['bdf'] / 'driver_override')
            if override not in ('', '(null)'):
                raise Failure('A driver_override exists for ' + device['bdf'])
        # Loading one module can claim every unbound device of that vendor.
        for device in self.snapshot['devices']:
            if device['vendor'] == vendor and not device['assignment']['eligible_for_host'] and device['driver'] == 'unbound':
                raise Failure('Assigned but unbound GPU must be reconciled before loading a native module: ' + device['bdf'])

    def intel_prepare(self, dry_run=False):
        devices = self.selected('intel')
        modules = set()
        for device in devices:
            if device['driver'] in ('i915', 'xe'):
                modules.add(device['driver'])
                continue
            alias = read(self.root / 'sys/bus/pci/devices' / device['bdf'] / 'modalias')
            resolved = run(['modprobe', '--resolve-alias', alias], required=False).split() if alias else []
            supported = set(resolved) & {'i915', 'xe'}
            if len(supported) != 1:
                raise Failure('Cannot select a supported native Intel module for ' + device['bdf'] + '; force-probe is not enabled', 4)
            modules.update(supported)
        self.stage = 'native-repair'
        firmware = self.intel_missing_firmware()
        if firmware:
            self.simulate(['pve-firmware'], reinstall=True)
            if dry_run:
                log('dry-run: would repair PVE firmware for: ' + ', '.join(firmware))
            else:
                run(['apt-get', '-y', '--no-install-recommends', 'install', '--reinstall', 'pve-firmware'])
                self.changed = True
                remaining = self.intel_missing_firmware()
                if remaining:
                    raise Failure('PVE firmware repair did not supply required Intel blobs: ' + ', '.join(remaining)
                                  + '. No conflicting Debian firmware package was installed', 4)
        missing = [module for module in sorted(modules)
                   if not run(['modinfo', '-k', self.kernel, '-F', 'filename', module], required=False)]
        if missing:
            owner = run(['dpkg-query', '-S', '/boot/vmlinuz-' + self.kernel])
            names = {line.split(': ', 1)[0] for line in owner.splitlines() if ': ' in line}
            if len(names) != 1 or not next(iter(names)).startswith(('proxmox-kernel-', 'pve-kernel-')):
                raise Failure('Cannot establish package ownership of the running Proxmox kernel')
            package = next(iter(names))
            self.simulate([package], reinstall=True)
            if not dry_run:
                run(['apt-get', '-y', '--no-install-recommends', 'install', '--reinstall', package])
                run(['depmod', '-a', self.kernel])
                self.changed = True
            else:
                log('dry-run: would repair the exact running kernel package ' + package)
        if dry_run:
            log('dry-run: would load native Intel module(s): ' + ', '.join(sorted(modules)))
            return
        for module in sorted(modules):
            run(['modprobe', module])
        if shutil.which('udevadm'):
            run(['udevadm', 'settle'])
        if self.changed:
            run(['update-initramfs', '-u', '-k', self.kernel])

    def intel_missing_firmware(self):
        if not shutil.which('journalctl'):
            return []
        journal = run(['journalctl', '-k', '-b', '--no-pager'], required=False)
        missing = set()
        for line in journal.splitlines():
            if not any(word in line.lower() for word in ('failed', 'enoent', 'error -2')):
                continue
            for token in line.split():
                token = token.strip('"\'(),:;')
                if not token.startswith(('i915/', 'xe/')):
                    continue
                path = Path(token)
                if '..' in path.parts or not re.fullmatch(r'[A-Za-z0-9._+/-]+', token):
                    raise Failure('Unsafe Intel firmware path reported by kernel: ' + token)
                target = self.root / 'lib/firmware' / token
                if not any(Path(str(target) + extension).exists() for extension in ('', '.zst', '.xz')):
                    missing.add(token)
        return sorted(missing)

    def native(self, vendor, profile='monitor', dry_run=False, check=False, monitor=False):
        self.inventory()
        if not self.selected(vendor):
            raise Failure('No eligible ' + vendor + ' GPU is available for host monitoring', 4)
        self.guard_native(vendor)
        if check or monitor:
            self.stage = 'verification'
            failed = [d['bdf'] for d in self.selected(vendor) if d['monitoring']['status'] != 'available']
            if failed:
                raise Failure('Native monitoring is unavailable for ' + ', '.join(failed), 4)
            if profile != 'monitor':
                self.dependencies(vendor, profile, check=True)
            if monitor:
                with open('/dev/tty', 'r+') as tty:
                    subprocess.run(['nvtop'], stdin=tty, stdout=tty, stderr=tty, check=True)
            return {'state': 'native-ready', 'devices': [d['bdf'] for d in self.selected(vendor)]}
        self.dependencies(vendor, profile, dry_run=dry_run)
        if vendor == 'amd':
            environment = dict(os.environ, PROXMOX_AMDGPU_ROOT=str(self.root).rstrip('/'),
                               PROXMOX_AMDGPU_NATIVE_ONLY='1',
                               PROXMOX_AMDGPU_SELECTED_BDFS=' '.join(d['bdf'] for d in self.selected('amd')))
            args = ['bash', str(self.support / 'setup/gpu.amd.sh')]
            if dry_run:
                args.append('--dry-run')
            self.stage = 'native-repair'
            text = run(args, env=environment)
            if text:
                log(text)
        else:
            self.intel_prepare(dry_run)
        self.inventory()
        ready = all(d['monitoring']['status'] == 'available' for d in self.selected(vendor))
        state = 'dry-run' if dry_run else ('native-ready' if ready else 'not-ready')
        # A missing live interface is not proof that a reboot will fix it.
        if not dry_run and not ready:
            raise Failure('Native monitoring is still unavailable; inspect driver/firmware logs and saved device outcomes', 4)
        return {'state': state, 'devices': [d['bdf'] for d in self.selected(vendor)]}

    def finish(self, state, error=None):
        self.inventory()
        atomic_json(self.state / 'inventory.json', self.snapshot)
        atomic_json(self.state / 'result.json', {'schema_version': 1, 'observed_at': now(),
                    'state': state, 'stage': self.stage, 'kernel': self.kernel,
                    'changed': self.changed, 'error': error})


def parser():
    result = argparse.ArgumentParser(description=__doc__)
    commands = result.add_subparsers(dest='action', required=True)
    inventory = commands.add_parser('inventory', help='print and save GPU facts')
    destination = inventory.add_mutually_exclusive_group()
    destination.add_argument('--stdout', action='store_true', help='do not save facts')
    destination.add_argument('--output', type=Path, help='override saved inventory path')
    dependencies = commands.add_parser('dependencies', help='resolve and install GPU prerequisites')
    dependencies.add_argument('--vendor', choices=['all', 'nvidia', 'intel', 'amd'], default='all')
    native = commands.add_parser('native', help='prepare native Intel/AMD monitoring')
    native.add_argument('--vendor', choices=['intel', 'amd'], required=True)
    native.add_argument('--monitor', action='store_true')
    for command in [dependencies, native]:
        command.add_argument('--profile', choices=['monitor', 'cuda', 'rocm'], default='monitor')
        command.add_argument('--dry-run', action='store_true')
        command.add_argument('--check', action='store_true')
    dependencies.add_argument('--tools-only', action='store_true', help=argparse.SUPPRESS)
    dependencies.add_argument('--no-nvidia-build', action='store_true', help=argparse.SUPPRESS)
    finish = commands.add_parser('finish', help=argparse.SUPPRESS)
    finish.add_argument('--state', required=True)
    finish.add_argument('--stage', required=True)
    finish.add_argument('--error')
    finish.add_argument('--changed', action='store_true')
    return result


def main():
    args = parser().parse_args()
    host = None
    mutating = args.action == 'finish' or (args.action in ('dependencies', 'native')
                    and not (args.dry_run or args.check or getattr(args, 'monitor', False)))
    try:
        host = Host()
        host.platform()
        if args.action in ('dependencies', 'native') and args.check and args.dry_run:
            raise Failure('Choose one of --check or --dry-run')
        if args.action == 'inventory':
            value = host.inventory()
            if not args.stdout:
                with host.lock():
                    # Reobserve after acquiring the writer lock.
                    value = host.inventory()
                    atomic_json(args.output or host.state / 'inventory.json', value)
        else:
            @contextmanager
            def context():
                if mutating:
                    with host.lock():
                        yield
                else:
                    yield
            with context():
                host.inventory()
                if mutating:
                    atomic_json(host.state / 'inventory.json', host.snapshot)
                if args.action == 'dependencies':
                    value = host.dependencies(args.vendor, args.profile, args.dry_run, args.check,
                                              args.tools_only, not args.no_nvidia_build)
                elif args.action == 'native':
                    if args.check and args.dry_run or args.monitor and (args.check or args.dry_run):
                        raise Failure('Choose one of --check, --dry-run or --monitor')
                    value = host.native(args.vendor, args.profile, args.dry_run, args.check, args.monitor)
                    if mutating:
                        host.finish(value['state'])
                else:
                    host.stage = args.stage
                    host.changed = args.changed
                    host.finish(args.state, args.error)
                    value = {'state': args.state}
        print(json.dumps(value, sort_keys=True))
        return 0
    except (Failure, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        code = error.code if isinstance(error, Failure) else 1
        log(f'error: stage={host.stage if host else "initialization"} exit={code}: {error}')
        if mutating and host and host.snapshot is not None:
            try:
                # Preserve the failure even if reobservation is unavailable.
                atomic_json(host.state / ('dependencies.result.json' if args.action == 'dependencies' else 'result.json'),
                            {'schema_version': 1, 'observed_at': now(), 'state': 'failed',
                             'stage': host.stage, 'kernel': host.kernel, 'changed': host.changed,
                             'error': str(error)})
            except OSError as recording_error:
                log('Cannot record failure: ' + str(recording_error))
        return code


if __name__ == '__main__':
    sys.exit(main())
