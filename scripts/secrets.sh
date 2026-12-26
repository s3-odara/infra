#!/usr/bin/env bash
set -euo pipefail
umask 077

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$script_dir/lib.sh"
workdir=
orig_args=("$@")
trap '[[ -z $workdir ]] || rm -rf -- "$workdir"' EXIT

usage() {
  cat <<'EOF'
Usage:
  just manage-secrets init <HOST> [GUEST]
  just manage-secrets install <USER@HOST> [GUEST...]

Run both commands on the management terminal.
init creates a host or guest age identity and regenerates .sops.yaml.
install places missing guest keys over SSH (all configured guests by default).
install-host provisions the host key. Run upgrade-guests after guest setup.
EOF
}

ensure_tools() {
  [[ ${INFRA_SECRETS_TOOLS:-} == 1 ]] && return

  exec nix shell \
    "git+file://$repo_root#sops" \
    "git+file://$repo_root#age" \
    "git+file://$repo_root#jq" \
    -c env INFRA_SECRETS_TOOLS=1 "$script_dir/secrets.sh" "${orig_args[@]}"
}

init_identity() {
  local namespace=$1
  local name=$2
  local secret_file="${namespace#"$repo_root"/}/secrets.sops.yaml"
  local identity recipient

  mkdir -p "${namespace%/*}"
  mkdir "$namespace" 2>/dev/null ||
    infra_fail "secret namespace already exists: $namespace"
  workdir=$(infra_make_secret_tmpdir infra-secrets)
  identity="$workdir/identity.age"
  age-keygen -o "$identity"
  recipient=$(age-keygen -y "$identity")

  if ! sops --config /dev/null encrypt \
    --pgp "$INFRA_ADMIN_PGP_FINGERPRINT" \
    --input-type binary \
    --output-type json \
    --output "$namespace/identity.sops.json" \
    "$identity"; then
    rm -rf -- "$namespace"
    infra_fail "failed to encrypt the age identity"
  fi

  printf '%s\n' "$recipient" >"$namespace/recipient.txt"
  chmod 0644 "$namespace/recipient.txt"
  "$script_dir/regenerate-sops.sh"

  echo "Initialized the age identity for $name locally"
  echo "Age recipient: $recipient"
  echo "Updated .sops.yaml"
  echo "Next, edit $secret_file with sops"
}

install_guests() {
  local target=$1 host guest guest_list namespace state size
  shift
  local -a remote=(ssh "${INFRA_SSH_BASE_OPTIONS[@]}" "$target")
  host=$("${remote[@]}" uname -n) || infra_fail "cannot determine the Incus host name"
  host=${host%%.*}
  infra_is_dns_label "$host" || infra_fail "invalid Incus host name: $host"
  guest_list=$(jq -er --arg host "$host" '.hosts[$host].guests[]' "$repo_root/topology.json") ||
    infra_fail "no guests configured for $host"

  local -a guests=("$@")
  if (($# == 0)); then
    mapfile -t guests <<<"$guest_list"
  fi
  for guest in "${guests[@]}"; do
    infra_is_dns_label "$guest" || infra_fail "invalid guest name: $guest"
    grep -Fxq -- "$guest" <<<"$guest_list" || infra_fail "guest $guest is not assigned to $host"
    namespace="$repo_root/secrets/guests/$host/$guest"
    if (($# == 0)) && [[ ! -d $namespace ]]; then
      continue
    fi
    [[ -f $namespace/identity.sops.json ]] || infra_fail "missing age identity for $host/$guest"

    # Check before asking the operator to decrypt the key. Fail on SSH or Incus errors.
    # shellcheck disable=SC2029
    state=$("${remote[@]}" incus exec -T "$guest" -- sh -c \
      "'if test -e /var/lib/sops-nix/key.txt; then echo present; else echo missing; fi'")
    if [[ $state == present ]]; then
      echo "Skipping $host/$guest: /var/lib/sops-nix/key.txt already exists"
      continue
    fi
    [[ $state == missing ]] || infra_fail "cannot check key for $host/$guest"

    workdir=$(infra_make_secret_tmpdir infra-secrets)
    infra_decrypt_age_identity "$namespace/identity.sops.json" "$workdir/identity.age" "$repo_root" ||
      infra_fail "failed to decrypt the age identity for $host/$guest"

    size=$(stat -c %s "$workdir/identity.age")
    # Publish the complete key atomically without replacing a concurrent installation.
    # shellcheck disable=SC2029
    "${remote[@]}" incus exec -T "$guest" -- sh -c "'$install_script'" sh "$size" <"$workdir/identity.age"
    rm -rf -- "$workdir"
    workdir=
    echo "Installed the age identity for $host/$guest"
  done
}

install_script=$(cat <<'EOF'
set -eu
directory=/var/lib/sops-nix
install -d -o root -g root -m 0700 "$directory"
temporary=$(mktemp "$directory/.key.txt.XXXXXX")
trap "rm -f -- $temporary" EXIT
cat >"$temporary"
test "$(stat -c %s "$temporary")" -eq "$1"
chown root:root "$temporary"
chmod 0600 "$temporary"
ln -T "$temporary" "$directory/key.txt"
EOF
)

case ${1:-} in
init)
  (($# == 2 || $# == 3)) || {
    usage >&2; exit 1
  }
  host=$2
  infra_is_dns_label "$host" || infra_fail "invalid host name: $host"
  ensure_tools
  if (($# == 2)); then
    jq -e --arg host "$host" '.hosts | has($host)' "$repo_root/topology.json" >/dev/null ||
      infra_fail "host not found in topology.json: $host"
    init_identity "$repo_root/secrets/hosts/$host" "$host"
  else
    guest=$3
    infra_is_dns_label "$guest" || infra_fail "invalid guest name: $guest"
    jq -e --arg host "$host" --arg guest "$guest" \
      '.hosts[$host].guests | index($guest) != null' "$repo_root/topology.json" >/dev/null ||
      infra_fail "guest $guest is not assigned to host $host"
    init_identity "$repo_root/secrets/guests/$host/$guest" "$host/$guest"
  fi
  ;;
install)
  [[ ${2:-} == ?*@?* && $2 != -* ]] || infra_fail "install requires USER@HOST"
  ensure_tools
  shift
  install_guests "$@"
  ;;
-h | --help) usage ;;
*)
  usage >&2; exit 1
  ;;
esac
