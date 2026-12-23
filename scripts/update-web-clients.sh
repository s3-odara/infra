#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$repo_root/scripts/lib.sh"

infra_init_updater "$repo_root" "$@"

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

upstream=https://git.sable.moe/SableClient/sable-next
infra_log "Resolving the latest stable Sable release"
curl --fail --silent --show-error --location --retry 3 --max-time 60 \
  https://git.sable.moe/api/v1/repos/SableClient/sable-next/releases/latest >"$tmp/release.json"
tag=$(jq -er 'select(.draft == false and .prerelease == false) | .tag_name' "$tmp/release.json") ||
  infra_fail "latest release is not a published stable release"
[[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || infra_fail "unexpected stable release tag: $tag"
version=${tag#v}
current_version=$(nix eval --raw --no-update-lock-file "git+file://$repo_root#sable.version")
if [[ $version == "$current_version" ]]; then
  echo "Sable $version is already up to date."
  exit 0
fi
[[ $(printf '%s\n' "$version" "$current_version" | sort -V | head -n 1) == "$current_version" ]] ||
  infra_fail "refusing to downgrade Sable $current_version to $version"

nix flake metadata --json "git+$upstream?ref=refs/tags/$tag&shallow=1" >"$tmp/source.json"
rev=$(jq -er '.locked.rev' "$tmp/source.json")
[[ $rev =~ ^[0-9a-f]{40}$ ]] || infra_fail "release did not resolve to a Git commit"
url="git+$upstream?ref=refs/tags/$tag&rev=$rev&shallow=1"
# Metadata may report a store path without materializing the source (lazy trees).
# Prefetch the resolved commit before reading files with external tools.
nix flake prefetch --json "$url" >"$tmp/prefetch.json"
source_path=$(jq -er '.storePath' "$tmp/prefetch.json")
[[ $(jq -er .version "$source_path/package.json") == "$version" ]] ||
  infra_fail "release tag and package version disagree"

infra_log "Pinning Sable $version at $rev (no main-branch or hash-rewrite fallback)"
infra_atomic_replace "$repo_root/flake.nix" awk -v url="$url" '
  /^[[:space:]]*sable-next\.url = ".*";$/ {
    print "    sable-next.url = \"" url "\";"
    count++
    next
  }
  { print }
  END { if (count != 1) exit 1 }
' || infra_fail "expected exactly one sable-next.url declaration"
(
  cd -- "$repo_root"
  # The changed input brings its own upstream lock; unrelated inputs stay pinned.
  nix flake lock
)

infra_log "Building the configured Sable site"
nix build --no-link --max-jobs 1 --cores 2 \
  "git+file://$repo_root#nixosConfigurations.aracha-ovh-nginx.config.system.build.sable"

git -C "$repo_root" diff --stat -p -- flake.nix flake.lock
