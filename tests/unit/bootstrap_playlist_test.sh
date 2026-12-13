#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "${TEST_TMP}"' EXIT

fail() { printf '[bootstrap.playlist.test][error] %s\n' "$*" >&2; exit 1; }
log() { :; }
log.error() { printf '%s\n' "$*" >&2; }
source "${ROOT}/bootstrap/release.common.sh"

PAGES_BASE_URL="https://pages.invalid/proxmox"
DEBIAN_BASE_URL="${PAGES_BASE_URL}/ansible/debian"
DELL_BASE_URL="${PAGES_BASE_URL}/ansible/dell"
MERGED_GROUP_VARS_PATH="${TEST_TMP}/vars.yml"
printf '{}\n' > "${MERGED_GROUP_VARS_PATH}"
EVENTS="${TEST_TMP}/events"

# Copy repository fixtures in place of network access. No host tasks run.
wget() {
  [[ "$#" == 3 && "$1" == -qO ]] || fail 'unexpected wget arguments'
  local dest="$2" url="$3" path
  printf 'fetch %s\n' "${url}" >> "${EVENTS}"
  path="${url#${PAGES_BASE_URL}/}"
  [[ "${path}" != "${url}" ]] || return 1
  [[ "${path}" != "${MISSING_PATH:-}" ]] || return 1
  if [[ "${path}" == "${EMPTY_PATH:-}" ]]; then
    : > "${dest}"
  elif [[ "${path}" == ansible/dell/fixture.yml ]]; then
    printf '%s\n' '---' '[]' > "${dest}"
  else
    cp "${ROOT}/${path}" "${dest}"
  fi
}

ansible.runtime.run() {
  local playbook="${!#}"
  if [[ "${playbook}" == */proxmox/pve/users.yml ]]; then
    [[ -s "${TMP_DIR}/proxmox/pve/guard.yml" ]] || fail 'guard import missing'
    [[ -s "${TMP_DIR}/debian/users.yml" ]] || fail 'Debian users import missing'
  fi
  printf 'run %s\n' "${playbook#${TMP_DIR}/}" >> "${EVENTS}"
  [[ "${playbook}" != "${FAIL_PLAYBOOK:-}" ]]
}

for RELEASE_LABEL in 6.4 9.1; do
  BASE_URL="${PAGES_BASE_URL}/ansible/release/${RELEASE_LABEL}"
  TMP_DIR="${TEST_TMP}/${RELEASE_LABEL}"
  PLAYLIST_PATH="${ROOT}/ansible/release/${RELEASE_LABEL}/install.playbooks.txt"
  : > "${EVENTS}"
  run.playlist
  grep -Fqx "fetch ${BASE_URL}/enterprise.yml" "${EVENTS}" || fail 'release URL changed'
  if [[ "${RELEASE_LABEL}" == 9.1 ]]; then
    grep -Fqx "fetch ${PAGES_BASE_URL}/ansible/proxmox/pve/guard.yml" "${EVENTS}" || fail 'guard URL incorrect'
    grep -Fqx "fetch ${PAGES_BASE_URL}/ansible/proxmox/pve/users.yml" "${EVENTS}" || fail 'users URL incorrect'
    grep -Fqx "fetch ${DEBIAN_BASE_URL}/users.yml" "${EVENTS}" || fail 'Debian URL incorrect'
    if grep -Eq '^run (proxmox/pve/guard|debian/users)[.]yml$' "${EVENTS}"; then
      fail 'import dependency executed as a standalone playbook'
    fi
    # Syntax validation resolves relative imports in the downloaded tree.
    if command -v ansible-playbook >/dev/null 2>&1; then
      ANSIBLE_LOCAL_TEMP="${TEST_TMP}/ansible-local" \
      ANSIBLE_REMOTE_TEMP="${TEST_TMP}/ansible-remote" \
        ansible-playbook -i localhost, -c local --syntax-check \
        -e "@${MERGED_GROUP_VARS_PATH}" \
        "${TMP_DIR}/proxmox/pve/users.yml" >/dev/null
    fi
  fi
done

fetch.playbook dell/fixture.yml
[[ -s "${TMP_DIR}/dell/fixture.yml" ]] || fail 'Dell destination changed'
grep -Fqx "fetch ${DELL_BASE_URL}/fixture.yml" "${EVENTS}" || fail 'Dell URL changed'

# CRLF and trailing whitespace must not break dependency declarations.
PLAYLIST_PATH="${TEST_TMP}/playlist.txt"
printf '# comment\r\n\r\n# dependency: proxmox/pve/guard.yml  \r\n# dependency: debian/users.yml\r\nproxmox/pve/users.yml\r\n' > "${PLAYLIST_PATH}"
: > "${EVENTS}"
run.playlist
[[ "$(tail -1 "${EVENTS}")" == 'run proxmox/pve/users.yml' ]] || fail 'wrapper did not run last'

for failure_kind in missing empty; do
  MISSING_PATH=""
  EMPTY_PATH=""
  if [[ "${failure_kind}" == missing ]]; then
    MISSING_PATH=ansible/proxmox/pve/guard.yml
  else
    EMPTY_PATH=ansible/proxmox/pve/guard.yml
  fi
  : > "${EVENTS}"
  if (run.playlist) > "${TEST_TMP}/failure.log" 2>&1; then
    fail "${failure_kind} dependency was accepted"
  fi
  if grep -q '^run ' "${EVENTS}"; then
    fail "Ansible ran after ${failure_kind} dependency"
  fi
done
unset MISSING_PATH EMPTY_PATH

printf 'enterprise.yml\nbootstrap.yml\n' > "${PLAYLIST_PATH}"
FAIL_PLAYBOOK="${TMP_DIR}/enterprise.yml"
: > "${EVENTS}"
if (run.playlist) > "${TEST_TMP}/failure.log" 2>&1; then
  fail 'Ansible failure was accepted'
fi
if grep -q 'bootstrap.yml' "${EVENTS}"; then
  fail 'playlist continued after Ansible failure'
fi

printf '[bootstrap.playlist.test][ok] release routing, imports, dependencies, and failure handling passed\n'
