#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$repo_root/scripts/lib.sh"

usage() {
  cat <<'EOF'
Usage: update-flake.sh

Update all flake inputs and regenerate tracked files derived from those inputs.
This changes flake.lock and may change host-specific generated files, but does
not run the PR validation checks or deploy a NixOS system.

Run this script as a normal user from any directory. Tracked changes must be
committed or stashed first; unrelated untracked files are allowed.
EOF
}

infra_init_updater "$repo_root" "$@"

cd -- "$repo_root"

infra_log "Updating flake inputs"
nix flake update

shopt -s nullglob
kernel_configs=(hosts/*/kernel.config)

for config_file in "${kernel_configs[@]}"; do
  configuration=$(basename "$(dirname "$config_file")")
  infra_log "Regenerating $config_file"
  generated=$(nix build --no-link --print-out-paths \
    "git+file://$repo_root#nixosConfigurations.$configuration.config.system.build.kernelConfig")
  install -m 0644 "$generated" "$config_file"
done

infra_log "Files updated"
git -C "$repo_root" diff --stat -p -- flake.lock "${kernel_configs[@]}"
