#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FIXTURE_DIR="$(mktemp -d)"
trap 'rm -rf "${FIXTURE_DIR}"' EXIT
mkdir -p "${FIXTURE_DIR}/bin"

cat > "${FIXTURE_DIR}/os-release" <<'EOF'
ID=debian
VERSION_CODENAME=trixie
EOF

cat > "${FIXTURE_DIR}/bin/pveversion" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_PVE_VERSION:-pve-manager/9.2.1/test}"
EOF
cat > "${FIXTURE_DIR}/bin/systemd-detect-virt" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${FAKE_CONTAINER:-}" ]]; then printf '%s\n' "${FAKE_CONTAINER}"; exit 0; fi
exit 1
EOF
cat > "${FIXTURE_DIR}/bin/getent" <<'EOF'
#!/usr/bin/env bash
name="${3:-${2:-}}"
case " ${FAKE_USERS:-root app agent proxmox} " in
  *" ${name} "*) printf '%s:x:1000:1000::/home/%s:/bin/bash\n' "${name}" "${name}" ;;
  *) exit 2 ;;
esac
EOF
chmod 0755 "${FIXTURE_DIR}/bin/"*

run_node_function() {
  local function_name="$1"
  shift
  PATH="${FIXTURE_DIR}/bin:${PATH}" \
  PROXMOX_RUNNER_SOURCE_ONLY=1 \
  PROXMOX_TEST_OS_RELEASE_PATH="${FIXTURE_DIR}/os-release" \
  bash -c 'source "$1"; shift; "$@"' bash "${ROOT}/setup/cli/node.sh" "${function_name}" "$@"
}

run_node_function require.pve9.trixie.host

if FAKE_PVE_VERSION='pve-manager/8.4.1/test' run_node_function require.pve9.trixie.host >/dev/null 2>&1; then
  echo '[pve_tooling_policy_test][error] PVE 8 was accepted'
  exit 1
fi
if FAKE_CONTAINER='lxc' run_node_function require.pve9.trixie.host >/dev/null 2>&1; then
  echo '[pve_tooling_policy_test][error] LXC was accepted as a native PVE host'
  exit 1
fi
if FAKE_USERS='root app agent' run_node_function require.managed.accounts >/dev/null 2>&1; then
  echo '[pve_tooling_policy_test][error] partial managed account set was accepted'
  exit 1
fi
FAKE_USERS='root app agent proxmox' run_node_function require.managed.accounts

PROXMOX_RUNNER_SOURCE_ONLY=1 \
PROXMOX_TEST_OS_RELEASE_PATH="${FIXTURE_DIR}/os-release" \
PROXMOX_CLI_NODE_MODE=upgrade \
TMP_DIR="${FIXTURE_DIR}/upgrade" \
bash -c 'source "$1"; write.extra.vars' bash "${ROOT}/setup/cli/node.sh"
grep -Fq 'node_install_policy: "always"' "${FIXTURE_DIR}/upgrade/cli.node.extra-vars.yml"

PROXMOX_RUNNER_SOURCE_ONLY=1 \
PROXMOX_TEST_OS_RELEASE_PATH="${FIXTURE_DIR}/os-release" \
PROXMOX_CLI_NODE_MODE=apply \
TMP_DIR="${FIXTURE_DIR}/apply" \
bash -c 'source "$1"; write.extra.vars' bash "${ROOT}/setup/cli/node.sh"
grep -Fq 'node_install_policy: "if_missing_or_too_old"' "${FIXTURE_DIR}/apply/cli.node.extra-vars.yml"
grep -Fq 'node_install_scope: "shared"' "${FIXTURE_DIR}/apply/cli.node.extra-vars.yml"
grep -Fq 'node_shared_nvm_dir: "/usr/local/lib/nvm"' "${FIXTURE_DIR}/apply/cli.node.extra-vars.yml"

grep -Fq 'state: present' "${ROOT}/ansible/debian/users.yml"
grep -Fq 'node_runtime_ok=1' "${ROOT}/ansible/debian/node.yml"
grep -Fq "node_install_policy == 'always'" "${ROOT}/ansible/debian/node.yml"
grep -Fq 'node_realpath=/root/' "${ROOT}/ansible/debian/node.yml"

# Exercise the users runner and its actual production account task on Linux CI.
python3 - "${ROOT}" "${FIXTURE_DIR}" <<'PYUSERS'
import json
import os
import socket
import subprocess
import sys
from pathlib import Path

import yaml
from passlib.hash import sha512_crypt

root, fixture = map(Path, sys.argv[1:])
runner = root / "setup/pve/users.sh"
extra_vars = fixture / "users/pve.users.extra-vars.yml"
env = dict(os.environ, PROXMOX_RUNNER_SOURCE_ONLY="1", TMP_DIR=str(extra_vars.parent))


def generate(*args):
    subprocess.run(["bash", "-c", 'source "$1"; shift; parse.args "$@"; require.valid.mode; write.extra.vars',
                    "fixture", str(runner), *args], env=env, check=True, capture_output=True, text=True)
    return json.loads(extra_vars.read_text())


assert [user["name"] for user in generate()["user_defs"]] == ["root", "app", "agent", "proxmox"]
assert generate()["bootstrap_default_user_update_password"] == "always"
names = [f"pve-flag-gpt-{os.getpid()}", f"pve-flag-mango-{os.getpid()}"]
values = generate("preflight", "--user", names[0], "--user", names[1], "--user", names[0])
assert values["user_defs"] == [{"name": name} for name in names]
assert values["bootstrap_default_user_update_password"] == "on_create"
preflight = subprocess.run(
    ["bash", "-c", 'source "$1"; shift; parse.args "$@"; run.preflight', "fixture", str(runner),
     "preflight", "--user", names[0], "--user", names[1]],
    env=env | {"PATH": f"{fixture}/bin:{env['PATH']}", "FAKE_USERS": names[0]},
    check=True, capture_output=True, text=True)
assert f"Account {names[0]}: present" in preflight.stderr
assert f"Account {names[1]}: missing (will be created)" in preflight.stderr
for args in (("--user",), ("--user", "bad:name"), ("--user", "bad name"),
             ("--user", "-option"), ("--user", "a" * 33), ("--unknown",)):
    result = subprocess.run(["bash", "-s", "--", *args], input=runner.read_text(),
                            env=env | {"PROXMOX_RUNNER_SOURCE_ONLY": "0"}, capture_output=True, text=True)
    assert result.returncode != 0, args
    assert "[setup.pve.users][error]" in result.stderr, result.stderr

production = yaml.safe_load((root / "ansible/debian/users.yml").read_text())[0]
account_task = next(task for task in production["tasks"]
                    if task.get("name") == "Ensure users exist with the configured credential policy")
play = fixture / "custom-users.yml"
play.write_text(json.dumps([dict(hosts="localhost", connection="local", become=True,
                                gather_facts=False, vars=production["vars"], tasks=[account_task])]))
command = ["ansible-playbook", "-i", "localhost,", "-e", f"@{extra_vars}", str(play)]
created = []
ssh_pid = fixture / "sshd.pid"
try:
    for name in names:
        assert subprocess.run(["getent", "passwd", name], capture_output=True).returncode == 2
        created.append(name)
    subprocess.run(command, check=True, capture_output=True, text=True)
    for name in names:
        account = subprocess.check_output(["getent", "passwd", name], text=True).strip().split(":")
        assert account[-1] == "/bin/bash"
        assert Path(account[-2]).is_dir()
        assert "sudo" in subprocess.check_output(["id", "-nG", name], text=True).split()
        password_hash = subprocess.check_output(["sudo", "getent", "shadow", name], text=True).split(":")[1]
        assert sha512_crypt.verify(name, password_hash)
    subprocess.run(["sudo", "chpasswd"], input="".join(f"{name}:changed-fixture-password\n" for name in names),
                   text=True, check=True, capture_output=True)
    before = [subprocess.check_output(["sudo", "getent", "shadow", name], text=True) for name in names]
    generate("apply", "--user", names[0], "--user", names[1])
    subprocess.run(command, check=True, capture_output=True, text=True)
    after = [subprocess.check_output(["sudo", "getent", "shadow", name], text=True) for name in names]
    assert before == after, "Custom account passwords changed on rerun"

    # Run the production SSH account tasks against an isolated daemon.
    ssh_config = fixture / "sshd_config"
    key = fixture / "ssh_host_ed25519_key"
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key)], check=True)
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        port = listener.getsockname()[1]
    ssh_config.write_text(f"HostKey {key}\nPidFile {ssh_pid}\nListenAddress 127.0.0.1\n"
                          f"Port {port}\nUsePAM no\nPasswordAuthentication yes\n"
                          "AllowUsers root agent proxmox operator@127.0.0.1\n")
    askpass = fixture / "askpass"
    askpass.write_text("#!/bin/sh\nprintf '%s\\n' changed-fixture-password\n")
    askpass.chmod(0o755)
    subprocess.run(["sudo", "mkdir", "-p", "/run/sshd"], check=True)
    subprocess.run(["sudo", "/usr/sbin/sshd", "-f", str(ssh_config), "-E", str(fixture / "sshd.log")], check=True)
    ssh_command = ["ssh", "-p", str(port), "-o", "ConnectTimeout=5", "-o", "StrictHostKeyChecking=no",
                   "-o", "UserKnownHostsFile=/dev/null", "-o", "PreferredAuthentications=password",
                   "-o", "PubkeyAuthentication=no", "-o", "NumberOfPasswordPrompts=1"]
    ssh_env = dict(os.environ, SSH_ASKPASS=str(askpass), SSH_ASKPASS_REQUIRE="force", DISPLAY=":0")
    denied = subprocess.run(ssh_command + [f"{names[0]}@127.0.0.1", "id", "-un"], env=ssh_env,
                            start_new_session=True, capture_output=True, text=True, timeout=15)
    assert denied.returncode != 0, "Fixture must reproduce denied SSH login"
    pve_play = yaml.safe_load((root / "ansible/proxmox/pve/users.yml").read_text())[2]
    ssh_tasks = [task for task in pve_play["tasks"] if task["name"] in {
        "Read effective SSH account access", "Collect existing SSH allowed accounts",
        "Add managed accounts to the SSH allowlist"}]
    ssh_play = fixture / "ssh-users.yml"
    ssh_play.write_text(json.dumps([dict(hosts="localhost", connection="local", become=True,
        gather_facts=False, vars=dict(ansible_python_interpreter="/usr/bin/python3",
                                     pve_users_sshd_config_path=str(ssh_config)), tasks=ssh_tasks,
        handlers=[dict(name="Reload SSH for managed users", **{"ansible.builtin.command": {
            "argv": ["kill", "-HUP", ssh_pid.read_text().strip()]}})])]))
    ssh_apply = ["ansible-playbook", "-i", "localhost,", "-e", f"@{extra_vars}", str(ssh_play)]
    subprocess.run(ssh_apply, check=True, capture_output=True, text=True)
    for name in names:
        login = subprocess.run(ssh_command + [f"{name}@127.0.0.1", "id", "-un"], env=ssh_env,
                               start_new_session=True, capture_output=True, text=True, timeout=15)
        assert login.returncode == 0 and login.stdout.strip() == name, login.stderr
    first_config = ssh_config.read_text()
    generate("--user", names[0])
    subprocess.run(ssh_apply, check=True, capture_output=True, text=True)
    assert ssh_config.read_text() == first_config, "Subset rerun removed existing SSH access"
    assert "operator@127.0.0.1" in first_config
except subprocess.CalledProcessError as error:
    print(error.stdout or "", file=sys.stderr)
    print(error.stderr or "", file=sys.stderr)
    raise
finally:
    if ssh_pid.exists():
        subprocess.run(["sudo", "kill", ssh_pid.read_text().strip()], capture_output=True)
    for name in created:
        subprocess.run(["sudo", "userdel", "--remove", name], capture_output=True)
PYUSERS

echo '[pve_tooling_policy_test][ok] custom users preserve passwords and can log in through the SSH allowlist'

echo '[pve_tooling_policy_test][ok] PVE guards, account gates, and Node mode policy are enforced'
