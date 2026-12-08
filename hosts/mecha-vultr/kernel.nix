import ../../modules/host/kernel.nix {
  configfile = ./kernel.config;

  # Host hardware and the root filesystem boot path.
  requiredPlatformBuiltins = [
    "ACPI"
    "BLK_DEV_INITRD"
    "BTRFS_FS"
    "BTRFS_FS_POSIX_ACL"
    "DEVTMPFS"
    "EFI"
    "EFI_PARTITION"
    "EFI_STUB"
    "HW_RANDOM_VIRTIO"
    "PCI"
    "SERIAL_8250"
    "SERIAL_8250_CONSOLE"
    "TMPFS"
    "TTY"
    "UNIX98_PTYS"
    "VIRTIO"
    "VIRTIO_BALLOON"
    "VIRTIO_BLK"
    "VIRTIO_NET"
    "VIRTIO_PCI"
  ];
}
