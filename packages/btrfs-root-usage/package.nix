{ gawk, writeShellApplication }:

writeShellApplication {
  name = "btrfs-root-usage";
  runtimeInputs = [ gawk ];
  text = ''
    read_uint() {
      local value

      value=$(<"$1")
      [[ $value =~ ^[0-9]+$ ]] || {
        echo "Invalid numeric value in $1: $value" >&2
        exit 1
      }
      printf '%s\n' "$value"
    }

    root_dev=$(awk '$5 == "/" {
      for (i = 7; i <= NF; i++) {
        if ($i == "-" && $(i + 1) == "btrfs") {
          sub(/^.*\//, "", $(i + 2))
          print $(i + 2)
          exit
        }
      }
    }' /proc/self/mountinfo)
    [[ -n $root_dev ]] || {
      echo "Failed to resolve Btrfs root device from /proc/self/mountinfo" >&2
      exit 1
    }

    shopt -s nullglob
    btrfs_matches=(/sys/fs/btrfs/*/devices/"$root_dev")
    shopt -u nullglob
    (( ''${#btrfs_matches[@]} == 1 )) || {
      echo "Failed to resolve Btrfs sysfs directory for / (device: $root_dev)" >&2
      exit 1
    }
    btrfs_dir=''${btrfs_matches[0]%/devices/"$root_dev"}

    device_size=0
    for size_file in "$btrfs_dir"/devices/*/size; do
      sectors=$(read_uint "$size_file")
      ((device_size += sectors * 512))
    done
    ((device_size > 0)) || {
      echo "Failed to read Btrfs device size from $btrfs_dir" >&2
      exit 1
    }

    data_disk=$(read_uint "$btrfs_dir/allocation/data/disk_total")
    metadata_disk=$(read_uint "$btrfs_dir/allocation/metadata/disk_total")
    system_disk=$(read_uint "$btrfs_dir/allocation/system/disk_total")
    allocated=$((data_disk + metadata_disk + system_disk))
    if ((allocated > device_size)); then
      unallocated=0
    else
      unallocated=$((device_size - allocated))
    fi

    metadata_used=$(read_uint "$btrfs_dir/allocation/metadata/bytes_used")
    metadata_size=$(read_uint "$btrfs_dir/allocation/metadata/total_bytes")
    ((metadata_size > 0)) || {
      echo "Invalid Btrfs metadata total_bytes in $btrfs_dir" >&2
      exit 1
    }

    printf '%s %s %s %s\n' "$unallocated" "$device_size" "$metadata_used" "$metadata_size"
  '';
}
