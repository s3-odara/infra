#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$repo_root/scripts/lib.sh"

usage() {
  cat <<'EOF'
Usage: update-go.sh

Update Go module dependencies across packages/*/go.mod and refresh each
package's Nix vendorHash when go.mod or go.sum changes.

Run this script as a normal user from any directory. Tracked changes must be
committed or stashed first; unrelated untracked files are allowed.
EOF
}

infra_init_updater "$repo_root" "$@"

command -v go >/dev/null || infra_fail "go is required in PATH"
command -v nix >/dev/null || infra_fail "nix is required in PATH"

shopt -s nullglob
go_mods=("$repo_root"/packages/*/go.mod)
((${#go_mods[@]} > 0)) || infra_fail "no packages/*/go.mod found"

updated_paths=()

for go_mod in "${go_mods[@]}"; do
  pkg_dir=$(dirname "$go_mod")
  pkg=$(basename "$pkg_dir")
  pkg_rel="packages/$pkg"
  package_nix="$pkg_dir/package.nix"

  infra_log "Updating Go modules in $pkg_rel"
  GOTOOLCHAIN=local go -C "$pkg_dir" get -u ./...
  GOTOOLCHAIN=local go -C "$pkg_dir" mod tidy

  if git -C "$repo_root" diff --quiet -- "$pkg_rel/go.mod" "$pkg_rel/go.sum"; then
    echo "$pkg is already up to date."
    continue
  fi

  updated_paths+=("$pkg_rel")

  if ! grep -Eq '^[[:space:]]*vendorHash = "sha256-[^"]*";$' "$package_nix"; then
    infra_fail "vendorHash not found in $pkg_rel/package.nix"
  fi

  infra_log "Calculating vendorHash for $pkg"
  vendor_hash=$(infra_nix_fod_attr_hash "vendorHash for $pkg" "$repo_root" "$pkg.goModules")

  infra_atomic_replace "$package_nix" \
    sed "s|^\([[:space:]]*\)vendorHash = \"sha256-[^\"]*\";$|\1vendorHash = \"$vendor_hash\";|"

  nix build --no-link "git+file://$repo_root#$pkg.goModules" >/dev/null
done

if ((${#updated_paths[@]} > 0)); then
  infra_log "Files updated"
  git -C "$repo_root" diff --stat -p -- "${updated_paths[@]}"
fi
