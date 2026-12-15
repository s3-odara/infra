#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: update-go.sh

Update Go module dependencies across packages/*/go.mod and refresh each
package's Nix vendorHash when go.mod or go.sum changes.

Run this script as a normal user from any directory. Tracked changes must be
committed or stashed first; unrelated untracked files are allowed.
EOF
}

fail() {
  echo "update-go: $*" >&2
  exit 1
}

log() {
  printf '\n==> %s\n' "$*"
}

(($# == 0)) || {
  case ${1-} in
  -h | --help)
    usage
    exit 0
    ;;
  esac
  usage >&2
  fail "this command takes no arguments"
}

((EUID != 0)) || fail "refusing to run as root"

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
[[ -f "$repo_root/flake.nix" ]] || fail "flake.nix not found in repository root: $repo_root"

[[ -z $(git -C "$repo_root" status --porcelain --untracked-files=no) ]] ||
  fail "tracked changes must be committed or stashed first"

command -v go >/dev/null || fail "go is required in PATH"
command -v nix >/dev/null || fail "nix is required in PATH"

shopt -s nullglob
go_mods=("$repo_root"/packages/*/go.mod)
((${#go_mods[@]} > 0)) || fail "no packages/*/go.mod found"

updated_paths=()

for go_mod in "${go_mods[@]}"; do
  pkg_dir=$(dirname "$go_mod")
  pkg=$(basename "$pkg_dir")
  pkg_rel="packages/$pkg"
  package_nix="$pkg_dir/package.nix"

  log "Updating Go modules in $pkg_rel"
  GOTOOLCHAIN=local go -C "$pkg_dir" get -u ./...
  GOTOOLCHAIN=local go -C "$pkg_dir" mod tidy

  if git -C "$repo_root" diff --quiet -- "$pkg_rel/go.mod" "$pkg_rel/go.sum"; then
    echo "$pkg is already up to date."
    continue
  fi

  updated_paths+=("$pkg_rel")

  if ! grep -Eq '^[[:space:]]*vendorHash = "sha256-[^"]*";$' "$package_nix"; then
    fail "vendorHash not found in $pkg_rel/package.nix"
  fi

  log "Calculating vendorHash for $pkg"
  set +e
  build_output=$(nix build --no-link --impure --expr \
    "(builtins.getFlake \"git+file://$repo_root\").packages.\${builtins.currentSystem}.$pkg.goModules.overrideAttrs { outputHash = \"\"; outputHashAlgo = \"sha256\"; }" \
    2>&1)
  build_status=$?
  set -e
  ((build_status != 0)) || fail "empty vendorHash was unexpectedly accepted for $pkg"

  vendor_hash=$(printf '%s\n' "$build_output" |
    sed -n 's/^[[:space:]]*got:[[:space:]]*\(sha256-[A-Za-z0-9+\/=]*\).*$/\1/p' |
    tail -n 1)
  if [[ -z $vendor_hash ]]; then
    printf '%s\n' "$build_output" >&2
    fail "could not determine vendorHash for $pkg"
  fi

  temporary=$(mktemp "${package_nix}.update.XXXXXX")
  sed "s|^\([[:space:]]*\)vendorHash = \"sha256-[^\"]*\";$|\1vendorHash = \"$vendor_hash\";|" \
    "$package_nix" >"$temporary"
  chmod --reference="$package_nix" "$temporary"
  mv -- "$temporary" "$package_nix"

  nix build --no-link "git+file://$repo_root#$pkg.goModules" >/dev/null
done

if ((${#updated_paths[@]} > 0)); then
  log "Files updated"
  git -C "$repo_root" diff --stat -- "${updated_paths[@]}"
  git -C "$repo_root" diff -- "${updated_paths[@]}"
fi
