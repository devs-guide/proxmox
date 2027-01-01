#!/usr/bin/env bash
# Shared publication path policy; legacy references remain Ansible-relative.
feature.support.path() {
  local ref="$1"
  case "/${ref}/" in
    *'/../'*|*'//'*|*[[:space:]]*) printf 'Unsafe feature dependency: %s\n' "${ref}" >&2; return 1 ;;
  esac
  [[ -n "${ref}" && "${ref}" != /* ]] || return 1
  case "${ref}" in
    setup/*|cli/*|ansible/*) printf '%s\n' "${ref}" ;;
    *) printf 'ansible/%s\n' "${ref}" ;;
  esac
}
