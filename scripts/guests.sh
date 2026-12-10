#!/usr/bin/env bash
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
host=$(uname -n)
host=${host%%.*}

fail() {
  echo "guests: $*" >&2
  exit 1
}

wait_for_guest() {
  local guest=$1
  local _
  for _ in {1..60}; do
    incus exec -T "$guest" -- true >/dev/null 2>&1 && return
    sleep 2
  done
  fail "timed out waiting for $guest"
}

copy_secrets() {
  local guest=$1
  local ciphertext="$main_source/secrets/guests/$host/$guest/secrets.sops.yaml"
  [[ -e $ciphertext ]] || return 0
  [[ -f $ciphertext ]] || fail "encrypted secrets path is not a file for $guest"
  incus exec -T "$guest" -- sh -c "$(<"$script_dir/install-guest-ciphertext.sh")" \
    <"$ciphertext" || fail "failed to copy encrypted secrets into $guest"
}

if (($# == 0)); then
  if ! guest_list=$(incus list --format csv --columns n); then
    fail "could not enumerate Incus guests"
  fi
  [[ -n $guest_list ]] || fail "no guests found"
  mapfile -t guests <<<"$guest_list"
else
  guests=("$@")
fi
((${#guests[@]} > 0)) || fail "no guests found"

source_info=$(nix flake prefetch --refresh --json github:s3-odara/infra/main)
main_commit=$(jq -er '.locked.rev | select(type == "string")' <<<"$source_info")
main_source=$(jq -er '.storePath | select(type == "string")' <<<"$source_info")
[[ $main_commit =~ ^[0-9a-f]{40}$ ]] || fail "could not resolve GitHub main commit"
[[ $main_source == /nix/store/* && -d $main_source ]] ||
  fail "GitHub main snapshot path is invalid"
echo "Using GitHub main commit $main_commit from $main_source for every guest"

# Bootstrap freshly created guests before modules/cachix.nix has been activated.
mapfile -t cachix_options < <(
  jq -er '
    select((.cache_name | type == "string" and length > 0) and (.public_key | type == "string" and length > 0))
    | "--option", "extra-substituters", "https://\(.cache_name).cachix.org",
      "--option", "extra-trusted-public-keys", .public_key
  ' "$main_source/cachix.json"
)
((${#cachix_options[@]} == 6)) || fail "invalid cachix configuration"

declare -A guest_outputs
for guest in "${guests[@]}"; do
  [[ $guest =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || fail "invalid guest name: $guest"
  incus info "$guest" >/dev/null || fail "guest not found: $guest"
  echo "Waiting for $guest..."
  wait_for_guest "$guest"
  echo "Fetching configuration for $guest..."
  out=$(
    incus exec -T "$guest" -- nix build \
      --option experimental-features "nix-command flakes" \
      "${cachix_options[@]}" \
      --no-link \
      --print-out-paths \
      --max-jobs 0 \
      --option builders "" \
      --option always-allow-substitutes true \
      --option narinfo-cache-negative-ttl 0 \
      "github:s3-odara/infra/$main_commit#nixosConfigurations.$guest.config.system.build.toplevel"
  ) ||
    fail "could not fetch configuration for $guest; no guests were updated (ensure the Build and cache workflow has completed)"
  [[ $out == /nix/store/* && $out != *$'\n'* ]] || fail "unexpected build output path for $guest: $out"
  guest_outputs[$guest]=$out
done

# Do not copy secrets or activate any guest until every configuration is available.
for guest in "${guests[@]}"; do
  out=${guest_outputs[$guest]}
  copy_secrets "$guest"
  echo "Updating $guest..."
  incus exec -T "$guest" -- nix-env --profile /nix/var/nix/profiles/system --set "$out"
  incus exec -T "$guest" -- "$out/bin/switch-to-configuration" switch
  echo "Updated $guest"
done
