#!/usr/bin/env bash
set -euo pipefail
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$script_dir/lib.sh"
admin_pgp_fingerprint=$INFRA_ADMIN_PGP_FINGERPRINT
target=
workdir=
remote_key=
ssh_options=("${INFRA_SSH_BASE_OPTIONS[@]}")

make_local_workdir() {
  if [[ -d /dev/shm && -w /dev/shm ]]; then
    mktemp -d /dev/shm/infra-secrets.XXXXXXXX
  else
    mktemp -d
  fi
}

cleanup() {
  [[ -z $workdir ]] || rm -rf -- "$workdir"
  if [[ -n $remote_key && -n $target ]]; then
    # remote_key is generated remotely and validated before assignment.
    # shellcheck disable=SC2029
    ssh "${ssh_options[@]}" "$target" "rm -f -- '$remote_key'" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: secrets.sh [--target <user@address>] <init|restore> <guest|host>

The name "host" is reserved for the Incus host itself.
If --target is omitted, run directly on the current Incus host.
EOF
}

fail() {
  echo "secrets: $*" >&2
  exit 1
}

ensure_tools() {
  [[ ${INFRA_SECRETS_TOOLS:-} == 1 ]] && return

  local -a arguments=("$command" "$subject")
  [[ -z $target ]] || arguments=(--target "$target" "${arguments[@]}")
  exec nix shell \
    "git+file://$repo_root#sops" \
    "git+file://$repo_root#age" \
    -c env INFRA_SECRETS_TOOLS=1 "$script_dir/secrets.sh" "${arguments[@]}"
}

host_command() {
  if [[ -z $target ]]; then
    "$@"
  else
    # Callers only pass fixed commands and validated names.
    # shellcheck disable=SC2029
    ssh "${ssh_options[@]}" "$target" "$@"
  fi
}

install_key() {
  local key_file=$1
  local install_script quoted_script

  install_script=$(
    cat <<'EOF'
set -eu
directory=/var/lib/sops-nix
destination="$directory/key.txt"
install -d -o root -g root -m 0700 "$directory"
temporary=$(mktemp "$directory/.key.txt.XXXXXX")
source_file=${1:-}
trap 'rm -f -- "$temporary" ${source_file:+"$source_file"}' EXIT
if [ -z "$source_file" ]; then
  cat >"$temporary"
else
  cat "$source_file" >"$temporary"
  rm -f -- "$source_file"
fi
test -s "$temporary"
chown root:root "$temporary"
chmod 0600 "$temporary"
ln "$temporary" "$destination" 2>/dev/null || {
  echo "age identity already exists: $destination" >&2
  exit 1
}
rm -f -- "$temporary"
trap - EXIT
EOF
  )

  if [[ $subject == host ]]; then
    if [[ -z $target ]]; then
      doas sh -c "$install_script" <"$key_file"
    else
      remote_key=$(ssh "${ssh_options[@]}" "$target" 'umask 077; if [ -d /dev/shm ] && [ -w /dev/shm ]; then mktemp /dev/shm/infra-age-key.XXXXXXXX; else mktemp /tmp/infra-age-key.XXXXXXXX; fi')
      [[ $remote_key =~ ^(/dev/shm|/tmp)/infra-age-key\.[A-Za-z0-9]+$ ]] ||
        fail "invalid remote temporary path"
      # remote_key is generated remotely and restricted by the check above.
      # shellcheck disable=SC2029
      ssh "${ssh_options[@]}" "$target" "cat >'$remote_key'" <"$key_file"
      printf -v quoted_script "'%s'" "${install_script//\'/\'\\\'\'}"
      ssh "${ssh_options[@]}" -t "$target" doas sh -c "$quoted_script" sh "$remote_key"
      remote_key=
    fi
  elif [[ -z $target ]]; then
    incus exec "$subject" -- sh -c "$install_script" <"$key_file"
  else
    printf -v quoted_script "'%s'" "${install_script//\'/\'\\\'\'}"
    ssh "${ssh_options[@]}" "$target" incus exec "$subject" -- sh -c "$quoted_script" <"$key_file"
  fi
}

init_identity() {
  local identity recipient

  mkdir -p "${namespace%/*}"
  mkdir "$namespace" 2>/dev/null ||
    fail "secret namespace already exists: $namespace"
  workdir=$(make_local_workdir)
  identity="$workdir/identity.age"
  age-keygen -o "$identity"
  recipient=$(age-keygen -y "$identity")

  if ! sops --config /dev/null encrypt \
    --pgp "$admin_pgp_fingerprint" \
    --input-type binary \
    --output-type json \
    --output "$namespace/identity.sops.json" \
    "$identity"; then
    rm -rf -- "$namespace"
    fail "failed to encrypt the age identity"
  fi

  printf '%s\n' "$recipient" >"$namespace/recipient.txt"
  chmod 0644 "$namespace/recipient.txt"
  "$script_dir/regenerate-sops.sh"

  if ! install_key "$identity"; then
    echo "secrets: identity was archived but not installed; retry with restore" >&2
    return 1
  fi

  echo "Initialized the age identity for $name"
  echo "Age recipient: $recipient"
  echo "Updated .sops.yaml"
  echo "Next, edit $secret_file with sops"
}

restore_identity() {
  local encrypted_identity="$namespace/identity.sops.json"
  local identity

  [[ -f $encrypted_identity ]] ||
    fail "encrypted identity not found: $encrypted_identity"
  workdir=$(make_local_workdir)
  identity="$workdir/identity.age"
  sops decrypt \
    --input-type json \
    --output-type binary \
    --output "$identity" \
    "$encrypted_identity"
  chmod 0600 "$identity"
  install_key "$identity"
  echo "Restored the age identity for $name"
}

main() {
  if [[ ${1:-} == --target ]]; then
    (($# >= 2)) || fail "--target requires user@address"
    target=$2
    [[ $target == *@* && $target != -* ]] ||
      fail "target must have the form user@address"
    shift 2
  fi

  (($# == 2)) || {
    usage >&2
    exit 1
  }
  command=$1
  subject=$2
  case $command in init | restore) ;; *) fail "unknown command: $command" ;; esac
  infra_is_dns_label "$subject" || fail "invalid guest name: $subject"

  ensure_tools
  host=$(host_command uname -n) || fail "cannot determine the Incus host name"
  host=${host%%.*}
  infra_is_dns_label "$host" || fail "invalid Incus host name: $host"

  if [[ $subject == host ]]; then
    namespace="$repo_root/secrets/hosts/$host"
    name=$host
  else
    host_command incus info "$subject" >/dev/null ||
      fail "Incus guest not found: $subject"
    namespace="$repo_root/secrets/guests/$host/$subject"
    name="$host/$subject"
  fi
  secret_file="${namespace#"$repo_root"/}/secrets.sops.yaml"

  case $command in
  init) init_identity ;;
  restore) restore_identity ;;
  esac
}

main "$@"
