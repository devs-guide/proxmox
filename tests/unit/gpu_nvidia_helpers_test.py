#!/usr/bin/env python3
"""Exercise the shipped NVIDIA-only inventory/dependency entrypoints in Linux CI."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import unittest

if sys.platform != 'linux' or os.environ.get('GITHUB_ACTIONS') != 'true' or sys.version_info[:2] != (3, 13):
    raise SystemExit('NVIDIA helper fixtures require pinned Linux GitHub Actions / Python 3.13')

from gpu_nvidia_test import NvidiaRunnerTests


class NvidiaHelperTests(unittest.TestCase):
    setUp = NvidiaRunnerTests.setUp
    gpu = NvidiaRunnerTests.gpu
    without_dkms = NvidiaRunnerTests.without_dkms
    commands = NvidiaRunnerTests.commands
    mutations = NvidiaRunnerTests.mutations
    clear_commands = NvidiaRunnerTests.clear_commands
    run_runner = NvidiaRunnerTests.run_runner
    state = NvidiaRunnerTests.state

    def helper(self, name, *args, code=0, streamed=False, **overrides):
        script = self.repo / 'setup/gpu' / (name + '.sh')
        environment = dict(self.env, **{'FAKE_' + key: str(value) for key, value in overrides.items()})
        command = ['bash', '-s', '--', *args] if streamed else ['bash', str(script), *args]
        result = subprocess.run(command, input=script.read_text() if streamed else None,
                                env=environment, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertEqual(result.returncode, code, result.stdout + '\n' + result.stderr)
        return result

    def test_streamed_inventory_only_reports_nvidia_and_needs_no_driver(self):
        self.gpu('0000:61:00.0', device='0xffff', driver='nouveau')
        self.gpu('0000:29:00.0', vendor='0x1002')
        facts = json.loads(self.helper('inventory', '--stdout', streamed=True).stdout)
        self.assertEqual(facts['schema_version'], 1)
        self.assertEqual(facts['vendor'], 'nvidia')
        self.assertEqual([d['bdf'] for d in facts['devices']], ['0000:18:00.0', '0000:61:00.0'])
        self.assertEqual(facts['devices'][1]['device_id'], '0xffff')
        self.assertFalse((self.root / 'var').exists())
        self.assertFalse(self.mutations())

    def test_inventory_saves_empty_snapshot_and_accepts_custom_output(self):
        shutil.rmtree(self.root / 'sys/bus/pci/devices/0000:18:00.0')
        facts = json.loads(self.helper('inventory').stdout)
        self.assertEqual(facts['devices'], [])
        canonical = self.root / 'var/lib/proxmox-gpu/inventory.json'
        self.assertEqual(json.loads(canonical.read_text()), facts)
        custom = self.root / 'facts.json'
        self.helper('inventory', '--output', str(custom))
        self.assertEqual(json.loads(custom.read_text())['devices'], [])

    def test_standalone_dependencies_install_real_missing_dkms_and_are_idempotent(self):
        self.without_dkms()
        plan = json.loads(self.helper('dependencies', streamed=True).stdout)
        self.assertIn('dkms', [p['name'] for p in plan['packages']])
        self.assertTrue((self.bin / 'dkms').exists())
        state = self.root / 'var/lib/proxmox-gpu'
        self.assertEqual(json.loads((state / 'dependencies.result.json').read_text())['state'], 'ready')
        self.assertEqual(json.loads((state / 'inventory.json').read_text())['host']['kernel'], '7.0.14-33-pve')
        self.clear_commands()
        second = json.loads(self.helper('dependencies').stdout)
        self.assertFalse(second['would_change'])
        self.assertFalse(self.mutations())
        self.assertFalse(any(c[0] in ('make', 'nvidia-installer', 'modprobe') for c in self.commands()))

    def test_dependency_check_and_preview_leave_host_unchanged(self):
        self.without_dkms()
        result = self.helper('dependencies', '--check', code=4)
        self.assertTrue(json.loads(result.stdout)['would_change'])
        self.helper('dependencies', '--dry-run', streamed=True)
        self.assertFalse((self.bin / 'dkms').exists())
        self.assertFalse((self.root / 'var').exists())
        self.assertFalse((self.root / 'etc/ansible').exists())
        self.assertFalse(self.mutations())

    def test_failed_and_incomplete_dkms_installations_have_persisted_errors(self):
        self.without_dkms()
        self.helper('dependencies', code=1, APT_FAIL='1')
        self.helper('dependencies', code=1, SKIP_DKMS='1')
        outcome = json.loads((self.root / 'var/lib/proxmox-gpu/dependencies.result.json').read_text())
        self.assertEqual(outcome['state'], 'failed')
        self.assertIn('dkms', outcome['error'])
        self.assertFalse(any(c[0] in ('make', 'nvidia-installer', 'update-initramfs') for c in self.commands()))

    def test_header_candidate_and_unsafe_plan_fail_before_installation(self):
        self.helper('dependencies', '--dry-run', code=1, MISSING_CANDIDATE='proxmox-headers-7.0.14-33-pve')
        self.helper('dependencies', '--dry-run', code=1, APT_PLAN='Remv proxmox-ve [9.0]')
        self.helper('dependencies', '--dry-run', code=1, APT_PLAN='Inst libnvidia-ml1 (550 Debian)')
        self.assertFalse(self.mutations())

    def test_only_vfio_devices_do_not_trigger_driver_prerequisite_install(self):
        self.gpu(driver='vfio-pci')
        self.helper('dependencies', code=1)
        self.assertFalse(self.mutations())
        self.assertFalse((self.root / 'var').exists())

    def test_tools_only_installs_missing_nvtop_without_driver_packages(self):
        self.run_runner('--tools-only', MISSING_NVTOP='1')
        self.assertEqual(self.mutations(), [['apt-get', '-y', '--no-install-recommends', 'install', 'nvtop']])
        facts = json.loads((self.root / 'var/lib/proxmox-gpu/inventory.json').read_text())
        self.assertEqual(facts['devices'][0]['bdf'], '0000:18:00.0')

    def test_sourcing_helpers_does_not_run_an_entrypoint(self):
        command = ['bash', '-c', 'source "$1"; source "$2"', 'source-only',
                   str(self.repo / 'setup/gpu/inventory.sh'), str(self.repo / 'setup/gpu/dependencies.sh')]
        result = subprocess.run(command, env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, '')
        self.assertEqual(self.commands(), [])

    def test_compute_and_other_vendor_flags_are_outside_this_interface(self):
        self.helper('dependencies', '--profile', 'cuda', code=1)
        self.helper('dependencies', '--vendor', 'amd', code=1)
        self.assertFalse(self.mutations())
        self.assertFalse((self.root / 'var').exists())


if __name__ == '__main__':
    unittest.main()
