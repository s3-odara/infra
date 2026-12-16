{ ... }:

{
  # Vultr presents this VPS through UEFI and commonly exposes the disk as /dev/vda.
  # Verify with `lsblk` on the temporary OS before installing.
  infra.host.disko = {
    device = "/dev/vda";
    bootMode = "uefi";
  };

  infra.host.kernel = {
    configfile = ./kernel.config;
    requiredPlatformBuiltins = [
      "HW_RANDOM_VIRTIO"
      "VIRTIO_BLK"
    ];
  };

  infra.host.uplink.macAddress = "56:00:05:13:a4:8d";
}
