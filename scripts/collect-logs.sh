#!/usr/bin/env bash
# Run on the management terminal, not on the target host.
set -euo pipefail

usage() {
  printf 'Usage: bash collect-logs.sh HOST [LOCAL_PARENT]\n' >&2
}
validate_directory() {
  [[ $1 =~ ^/[a-zA-Z0-9_./-]+$ && /$1/ != *'/../'* ]] || {
    echo 'Expected a safe absolute collection directory.' >&2
    exit 2
  }
}
fetch_results() {
  local source=$1 result scp_status=0
  validate_directory "$source"
  mkdir -p -- "$parent"
  result=$(mktemp -d "$parent/$host.$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")
  printf 'Receiving into %s\n' "$result" >&2
  if scp "${ssh_options[@]}" \
    "$host:$source/collection.tar" "$result/collection.tar.partial"; then
    :
  else
    scp_status=$?
    rmdir -- "$result" 2>/dev/null || true
    return "$scp_status"
  fi
  # Rely on SCP over SSH for transfer integrity; do not claim archive validation.
  mv -- "$result/collection.tar.partial" "$result/collection.tar"
  printf 'received_utc=%s\nsource=%s:%s\ntransfer_exit=0\n' \
    "$(date -u +%FT%TZ)" "$host" "$source" >"$result/receipt.txt"
  printf 'Archive received (SCP transfer succeeded): %s/collection.tar\n' "$result"
  printf 'Not extracted. Inspect collection metadata for incomplete acquisition.\n'
}

if [[ ${1:-} == --help ]]; then
  usage
  exit 0
fi
(($# >= 1 && $# <= 2)) || {
  usage
  exit 2
}
host=$1
parent=${2:-log-collections}
[[ $host =~ ^[a-zA-Z0-9][a-zA-Z0-9_.@-]*$ ]] || {
  echo 'Invalid SSH destination' >&2
  exit 2
}
[[ -n $parent && $parent != -* ]] || {
  echo 'Invalid local parent directory' >&2
  exit 2
}
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=scripts/lib.sh
source "$script_dir/lib.sh"
umask 077
control=$(mktemp -d "${TMPDIR:-/tmp}/log-collection-ssh.XXXXXXXXXX")
infra_init_ssh_control_options "$control/%C" 60s
ssh_remote() {
  # shellcheck disable=SC2029 # Commands are fixed or use validated, quoted paths.
  ssh "${ssh_options[@]}" "$@"
}
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
cleanup() {
  ssh_remote -O exit "$host" >/dev/null 2>&1 || true
  rm -rf -- "$control"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# shellcheck disable=SC2016 # Inspect the remote environment and use its HOME.
remote_dir=$(ssh_remote -T "$host" '
  set -eu
  test "$(id -u)" -ne 0
  for tool in nixos-version incus zstd; do
    PATH=/run/current-system/sw/bin:/run/wrappers/bin:/usr/bin:/bin command -v "$tool" >/dev/null || {
      echo "$tool is required on the target (nothing will be installed)." >&2
      exit 1
    }
  done
  umask 077
  mktemp -d "$HOME/log-collection.XXXXXXXXXX"
')
validate_directory "$remote_dir"
[[ ${remote_dir##*/} =~ ^log-collection\.[[:alnum:]]+$ ]] || {
  echo 'Unexpected remote staging directory; collection not started.' >&2
  exit 1
}
tar -C "$script_dir" -cf - collect-logs-remote.sh |
  ssh_remote -T "$host" "umask 077; tar -C '$remote_dir' -xf -"
printf -v remote_command 'bash %q %q' "$remote_dir/collect-logs-remote.sh" "$remote_dir/results"
remote_status=0
cleanup_remote() {
  ssh_remote -T "$host" "rm -rf -- '$remote_dir'" >/dev/null 2>&1 ||
    printf 'Remote staging directory retained: %s:%s\n' "$host" "$remote_dir" >&2
}
# The PTY is for doas only. Binary output stays in remote files, not the PTY.
if ssh_remote -t "$host" "$remote_command"; then
  remote_status=0
else
  remote_status=$?
  if ((remote_status == 130)); then
    printf 'Remote collection interrupted; skipping transfer.\n' >&2
    cleanup_remote
    exit "$remote_status"
  fi
  printf 'Remote collection exited %s; attempting to fetch its partial result.\n' "$remote_status" >&2
fi
if fetch_results "$remote_dir/results"; then
  cleanup_remote
else
  fetch_status=$?
  printf 'Remote staging directory retained: %s:%s\n' "$host" "$remote_dir" >&2
  if ((remote_status != 0)); then
    printf 'Could not fetch partial archive from %s:%s/results.\n' "$host" "$remote_dir" >&2
    exit "$remote_status"
  fi
  exit "$fetch_status"
fi
exit "$remote_status"
