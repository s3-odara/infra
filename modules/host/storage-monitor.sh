#!/usr/bin/env bash
set -euo pipefail

threshold=80
btrfs_unallocated_min_bytes=$((2 * 1024 * 1024 * 1024))
btrfs_metadata_warn_unallocated_bytes=$((4 * 1024 * 1024 * 1024))
btrfs_metadata_threshold=90
project=user-1000
alerts=()

check_usage() {
  local name=$1 used=$2 total=$3 limit=${4:-$threshold}

  if [[ ! $used =~ ^[0-9]+$ || ! $total =~ ^[0-9]+$ ]]; then
    alerts+=("$name: invalid usage metrics (used=$used, total=$total)")
    return 0
  fi
  ((total > 0 && used * 100 >= total * limit)) || return 0
  alerts+=("$name: $((used * 100 / total))% ($(numfmt --to=iec-i --suffix=B "$used") / $(numfmt --to=iec-i --suffix=B "$total"))")
}

root_usage=$(df -B1 --output=used,size / | awk 'NR == 2 { print $1, $2 }')
read -r used total <<<"$root_usage"
check_usage "host root" "$used" "$total"

btrfs_usage=$(btrfs-root-usage)
read -r btrfs_unallocated btrfs_device_size metadata_used metadata_size <<<"$btrfs_usage"
if ((btrfs_unallocated < btrfs_unallocated_min_bytes)); then
  alerts+=("host btrfs unallocated: $(numfmt --to=iec-i --suffix=B "$btrfs_unallocated") / $(numfmt --to=iec-i --suffix=B "$btrfs_device_size") (metadata: $((metadata_used * 100 / metadata_size))%)")
elif ((btrfs_unallocated < btrfs_metadata_warn_unallocated_bytes)); then
  check_usage "host btrfs metadata" "$metadata_used" "$metadata_size" "$btrfs_metadata_threshold"
fi

containers=$(incus list --project "$project" --format csv --columns n)
while IFS= read -r container; do
  [[ -n $container ]] || continue
  container_usage=$(
    incus query "/1.0/storage-pools/default/volumes/container/$container/state?project=$project" |
      jq -r '.usage | "\(.used) \(.total)"'
  )
  read -r used total <<<"$container_usage"
  check_usage "container $container" "$used" "$total"
done <<<"$containers"

((${#alerts[@]})) || exit 0

printf -v message '%s\n' "${alerts[@]}"
notify-ntfy \
  --topic-file "$CREDENTIALS_DIRECTORY/ntfy-topic" \
  --title "Storage usage warning: $(hostname --short)" \
  -- "$message"
