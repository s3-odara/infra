#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: deploy-guest-closures.sh USER@HOST" >&2
}

fail() {
  echo "deploy-guest-closures: $*" >&2
  exit 1
}

(($# == 1)) || {
  usage
  exit 2
}

host=$1
[[ $host != -* ]] || fail "host must not start with a hyphen"
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$script_dir/lib.sh"
flake="git+file://$repo_root"

temporary=$(mktemp -d)
infra_init_ssh_control_options "$temporary/ssh" 4h
ssh_remote() {
  # shellcheck disable=SC2029 # callers intentionally provide audited remote commands
  ssh "${ssh_options[@]}" "$@"
}
cleanup() {
  ssh_remote -O exit "$host" >/dev/null 2>&1 || true
  rm -rf -- "$temporary"
}
trap cleanup EXIT

configuration=$(ssh_remote -T "$host" hostname -s)
infra_is_dns_label "$configuration" ||
  fail "remote returned an invalid hostname: $configuration"
guest_list=$(
  nix shell "$flake#jq" -c \
    "$script_dir/guest-list.sh" "$configuration"
)
[[ -n $guest_list ]] || fail "no guests configured for $configuration"
mapfile -t guests <<<"$guest_list"

declare -A outputs
targets=()
for guest in "${guests[@]}"; do
  targets+=("$flake#nixosConfigurations.$configuration-$guest.config.system.build.toplevel")
done

echo "Checking guests on $host..."
for guest in "${guests[@]}"; do
  ssh_remote -T "$host" "incus info '$guest' >/dev/null"
done

echo "Building all guest configurations..."
mapfile -t out_paths < <(nix build --no-link --print-out-paths "${targets[@]}")
((${#out_paths[@]} == ${#guests[@]})) ||
  fail "expected ${#guests[@]} build outputs, got ${#out_paths[@]}"
for i in "${!guests[@]}"; do
  outputs[${guests[$i]}]=${out_paths[$i]}
done

for guest in "${guests[@]}"; do
  closure="$temporary/$guest.closure"
  missing="$temporary/$guest.missing"
  nix-store --query --requisites "${outputs[$guest]}" >"$closure"

  ssh_remote -T "$host" \
    "incus exec -T '$guest' -- xargs -r nix-store --check-validity --print-invalid" \
    <"$closure" >"$missing"

  if [[ ! -s $missing ]]; then
    echo "$guest: closure is already present"
    continue
  fi

  mapfile -t missing_paths <"$missing"
  echo "$guest: transferring ${#missing_paths[@]} missing store paths..."
  nix-store --export "${missing_paths[@]}" |
    ssh_remote -T "$host" "incus exec -T '$guest' -- nix-store --import >/dev/null"
done

for guest in "${guests[@]}"; do
  out=${outputs[$guest]}
  echo "$guest: activating $out"
  ssh_remote -T "$host" \
    "incus exec -T '$guest' -- nix-env --profile /nix/var/nix/profiles/system --set '$out' && incus exec -T '$guest' -- '$out/bin/switch-to-configuration' switch"
done
