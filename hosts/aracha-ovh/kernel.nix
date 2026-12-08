import ../../modules/host/kernel.nix {
  configfile = ./kernel.config;

  # Host hardware and the root filesystem boot path.
  requiredPlatformBuiltins = [
    "ACPI"
    "BLK_DEV_INITRD"
    "BLK_DEV_SD"
    "BTRFS_FS"
    "BTRFS_FS_POSIX_ACL"
    "DEVTMPFS"
    "EFI_PARTITION"
    "PCI"
    "SCSI"
    "SCSI_VIRTIO"
    "SERIAL_8250"
    "SERIAL_8250_CONSOLE"
    "TMPFS"
    "TTY"
    "UNIX98_PTYS"
    "VIRTIO"
    "VIRTIO_BALLOON"
    "VIRTIO_CONSOLE"
    "VIRTIO_NET"
    "VIRTIO_PCI"
  ];
}
