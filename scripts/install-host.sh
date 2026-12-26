#!/usr/bin/env bash
set -euo pipefail

fail() {
  echo "install-host: $*" >&2
  exit 1
}

(($# == 2)) || fail "usage: $0 <nixos-configuration> <user@target-address>"

configuration=$1
target=$2

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$script_dir/lib.sh"

infra_is_dns_label "$configuration" ||
  fail "configuration must use at most 63 lowercase letters, digits, and internal hyphens"

[[ $target == *@* ]] || fail "target must have the form user@target-address"

[[ -f "$repo_root/hosts/$configuration/configuration.nix" ]] ||
  fail "host configuration not found: $configuration"

host_identity="$repo_root/secrets/hosts/$configuration/identity.sops.json"
[[ -f $host_identity ]] ||
  fail "missing $host_identity; run 'just manage-secrets init $configuration' first"
for rel in \
  "secrets/hosts/$configuration/secrets.sops.yaml" \
  "secrets/hosts/$configuration/recipient.txt" \
  "secrets/hosts/$configuration/identity.sops.json" \
  ".sops.yaml"; do
  git -C "$repo_root" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1 ||
    fail "$rel must be tracked in git before running install-host"
  git -C "$repo_root" diff HEAD --quiet -- "$rel" ||
    fail "$rel has uncommitted changes; commit before running install-host"
done

echo "WARNING: nixos-anywhere will repartition and overwrite $target."
read -r -p "Type '$configuration' to continue: " confirmation
[[ $confirmation == "$configuration" ]] || fail "installation cancelled"

extra_files=$(infra_make_secret_tmpdir nixos-extra-files)
trap 'rm -rf -- "$extra_files"' EXIT

install -d -m 755 "$extra_files/etc"
install -d -m 700 "$extra_files/etc/nixos-secrets"
password_hash="$extra_files/etc/nixos-secrets/me-password-hash"

echo "Enter the password that the me account will use for doas."
umask 077
nix shell "git+file://$repo_root#mkpasswd" -c mkpasswd -m yescrypt >"$password_hash"
[[ -s $password_hash ]] || fail "password hash generation failed"
chmod 600 "$password_hash"

echo "Decrypting host sops age identity for $configuration..."
install -d -m 755 "$extra_files/var" "$extra_files/var/lib"
install -d -m 700 "$extra_files/var/lib/sops-nix"
sops_key="$extra_files/var/lib/sops-nix/key.txt"
infra_decrypt_age_identity "$host_identity" "$sops_key" "$repo_root" ||
  fail "failed to decrypt host sops age identity"

# Build the noninteractive kexec image from the locked nixos-images input;
# never let nixos-anywhere download its mutable default release asset.
kexec_output=$(nix build --no-link --print-out-paths "git+file://$repo_root#kexec-installer")
[[ $kexec_output != *$'\n'* && -d $kexec_output ]] ||
  fail "locked kexec installer did not build the expected output directory: $kexec_output"
kexec="$kexec_output/nixos-kexec-installer-noninteractive-x86_64-linux.tar.gz"
[[ -f $kexec ]] || fail "locked kexec installer archive is missing: $kexec"
nix run "git+file://$repo_root#nixos-anywhere" -- \
  --flake "git+file://$repo_root#$configuration" \
  --target-host "$target" \
  --kexec "$kexec" \
  --extra-files "$extra_files"

echo
echo "Installation finished. Log in over wg-admin with: ssh me@10.77.4.1"
echo "Copy or clone this repository, run just apply-tofu, install guest keys, then run just upgrade-guests."
