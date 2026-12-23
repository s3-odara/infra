#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$repo_root/scripts/lib.sh"

infra_init_updater "$repo_root" "$@"

pins_file="$repo_root/packages/eturnal/pins.json"
git -C "$repo_root" ls-files --error-unmatch -- packages/eturnal/pins.json >/dev/null 2>&1 ||
  infra_fail "eturnal pins file must be tracked by Git"

infra_log "Finding the latest eturnal release"
version=$(gh release view --repo processone/eturnal --json tagName --jq .tagName)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || infra_fail "unexpected release tag: $version"
# Eturnal release tags are currently unsigned. Trust is deliberately limited to
# the official processone repository; GitHub resolves the release tag to the
# commit that is pinned below.
commit=$(gh api "repos/processone/eturnal/commits/$version" --jq .sha)
[[ $commit =~ ^[0-9a-f]{40}$ ]] || infra_fail "release tag did not resolve to a commit"

infra_log "Prefetching eturnal $version ($commit)"
source=$(nix store prefetch-file --json --unpack \
  "https://github.com/processone/eturnal/archive/$commit.tar.gz")
src_hash=$(jq --exit-status --raw-output .hash <<<"$source")
source_path=$(jq --exit-status --raw-output .storePath <<<"$source")
[[ -d $source_path ]] || infra_fail "prefetched source is not an unpacked directory"
[[ -f $source_path/rebar.lock ]] || infra_fail "prefetched source tree has no rebar.lock"

current_version=$(jq --exit-status --raw-output .version "$pins_file")
current_commit=$(jq --exit-status --raw-output .commit "$pins_file")
current_src_hash=$(jq --exit-status --raw-output .srcHash "$pins_file")
if [[ $version == "$current_version" && $commit == "$current_commit" && $src_hash == "$current_src_hash" ]]; then
  printf 'eturnal %s at %s is already up to date (upstream rebar.lock present)\n' \
    "$version" "$commit"
  exit 0
fi

# fetchRebar3Deps consumes this exact source and its upstream rebar.lock. Compute
# the locked dependency set's hash in memory first so pins.json stays untouched
# if the fetch fails; the package runs Rebar's get-deps against that lock.
infra_log "Calculating the Rebar3 dependency hash"
deps_hash=$(infra_nix_fod_hash "the Rebar3 dependency hash" --impure --expr \
  "(builtins.getFlake \"git+file://$repo_root\").packages.\${builtins.currentSystem}.eturnal.fetchDepsFor { version = \"$version\"; commit = \"$commit\"; srcHash = \"$src_hash\"; }")

# shellcheck disable=SC2016 # jq filter expressions.
infra_atomic_replace "$pins_file" \
  jq \
  --arg version "$version" \
  --arg commit "$commit" \
  --arg srcHash "$src_hash" \
  --arg depsHash "$deps_hash" \
  '.version = $version | .commit = $commit | .srcHash = $srcHash | .depsHash = $depsHash'

git -C "$repo_root" diff --stat -p -- packages/eturnal
