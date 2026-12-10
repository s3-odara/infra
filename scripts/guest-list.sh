#!/usr/bin/env bash
set -euo pipefail

(($# == 1)) || {
  echo "Usage: guest-list.sh HOST" >&2
  exit 2
}

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -- "$script_dir/.." && pwd -P)
# shellcheck source=scripts/lib.sh
source "$script_dir/lib.sh"
host=$1
infra_is_dns_label "$host" || {
  echo "guest-list: invalid host name: $host" >&2
  exit 1
}

jq -er --arg host "$host" '
  (.hosts[$host] // error("unknown host: " + $host)).guests[]
' "$repo_root/topology.json"
