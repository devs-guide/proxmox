"""Exercise the production cleanup with simulated packages and a Linux terminal."""

import os
import pty
import select
import shlex
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

RUNNER = Path(__file__).resolve().parents[2] / "setup/gpu/remove.sh"
PACKAGES = (
    ("glx-alternative-nvidia", "1.2.2"),
    ("glx-diversions", "1.2.2"),
    ("nvidia-legacy-check", "550.163.01-2"),
    ("nvidia-installer-cleanup", "20240109+1"),
)


class CleanupTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.marker = self.root / "usr/lib/nvidia/alternate-install-present"
        self.marker.parent.mkdir(parents=True)
        self.marker.touch()
        self.applied = self.root / "applied"
        self.env = dict(os.environ, PATH=f"{self.root}:{os.environ['PATH']}")
        inventory = "\n".join(f"{name}\t{name}\tamd64\t{version}\tinstalled"
                              for name, version in PACKAGES)
        plan = "\n".join(f"Purg {name} [{version}]" for name, version in PACKAGES)
        self.stub("dpkg", "printf 'amd64\\n'\n")
        self.stub("dpkg-query", f"""
case "$1" in
  -W)
    if [ ! -e {shlex.quote(str(self.applied))} ]; then
      printf '%s\\n' {shlex.quote(inventory)}
    fi
    ;;
  -S)
    [ "$2" = /usr/lib/nvidia/alternate-install-present ] || exit 1
    printf '%s\\n' 'nvidia-installer-cleanup: /usr/lib/nvidia/alternate-install-present'
    ;;
esac
""")
        self.stub("dkms", "exit 0\n")
        self.stub("apt-get", f"""
case " $* " in
  *" -s "*)
    printf '%s\\n' {shlex.quote(plan)}
    if [ "${{EXTRA_REMOVAL:-0}}" = 1 ]; then
      echo 'Purg proxmox-ve [9.1]'
    fi
    ;;
  *)
    printf '%s\\n' "$*" > {shlex.quote(str(self.applied))}
    rm -- {shlex.quote(str(self.marker))}
    ;;
esac
""")

    def stub(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/sh\n" + body)
        path.chmod(0o755)

    def command(self, dry_run=0):
        return ["bash", "-c", 'source "$1"; gpu_remove "$2" "$3"', "fixture",
                str(RUNNER), str(dry_run), str(self.root)]

    def without_terminal(self, dry_run=0):
        return subprocess.run(self.command(dry_run), env=self.env, start_new_session=True,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)

    def respond(self, answer):
        pid, fd = pty.fork()
        if pid == 0:
            with open(os.devnull, "rb") as stream:
                os.dup2(stream.fileno(), 0)
            os.execvpe("bash", self.command(), self.env)
        output = bytearray()
        sent = False
        deadline = time.monotonic() + 10
        try:
            while time.monotonic() < deadline:
                if not select.select([fd], [], [], 0.2)[0]:
                    continue
                try:
                    data = os.read(fd, 4096)
                except OSError:
                    break
                if not data:
                    break
                output.extend(data)
                if not sent and b"Proceed with removal? [y/N]" in output:
                    os.write(fd, answer)
                    sent = True
            else:
                os.kill(pid, signal.SIGKILL)
            _, status = os.waitpid(pid, 0)
            return os.waitstatus_to_exitcode(status), output.decode()
        finally:
            os.close(fd)

    def test_preview_lists_the_complete_observed_purge(self):
        result = self.without_terminal(dry_run=1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertCountEqual(result.stdout.splitlines(),
                              [f"Purg {name} {version}" for name, version in PACKAGES])
        self.assertTrue(self.marker.exists())
        self.assertFalse(self.applied.exists())

    def test_cancel_on_terminal_with_streamed_stdin(self):
        status, output = self.respond(b"\n")
        self.assertEqual(status, 1, output)
        self.assertIn("cleanup cancelled", output)
        self.assertTrue(self.marker.exists())
        self.assertFalse(self.applied.exists())

    def test_approve_on_terminal_with_streamed_stdin(self):
        status, output = self.respond(b"yes\n")
        self.assertEqual(status, 0, output)
        for name, version in PACKAGES:
            self.assertIn(f"Purg {name} {version}", output)
        self.assertIn("purge -- nvidia-installer-cleanup", self.applied.read_text())
        self.assertFalse(self.marker.exists())

    def test_missing_terminal_stops_cleanup(self):
        result = self.without_terminal()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires an interactive terminal", result.stderr)
        self.assertFalse(self.applied.exists())

    def test_unrelated_fifth_removal_is_rejected(self):
        self.env["EXTRA_REMOVAL"] = "1"
        result = self.without_terminal(dry_run=1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("unrelated package: proxmox-ve", result.stderr)
        self.assertFalse(self.applied.exists())

    def test_verified_runfile_uses_its_own_uninstaller(self):
        self.marker.unlink()
        self.stub("dpkg-query", '[ "$1" = -W ]\n')
        backup = self.root / "var/lib/nvidia/log"
        backup.parent.mkdir(parents=True)
        backup.write_text("580.173.02\nNVIDIA driver\n")
        installer = self.root / "usr/bin/nvidia-installer"
        installer.parent.mkdir(parents=True)
        self.stub("nvidia-installer", f"""
case "$1" in
  --version) echo 'nvidia-installer: version 580.173.02' ;;
  --sanity) exit 0 ;;
  *) rm -- {shlex.quote(str(backup))} ;;
esac
""")
        (self.root / "nvidia-installer").rename(installer)
        installer.with_name("nvidia-uninstall").symlink_to(installer)
        status, output = self.respond(b"yes\n")
        self.assertEqual(status, 0, output)
        self.assertIn("NVIDIA runfile 580.173.02", output)
        self.assertFalse(backup.exists())
        self.assertFalse(self.applied.exists())


if __name__ == "__main__":
    unittest.main()
