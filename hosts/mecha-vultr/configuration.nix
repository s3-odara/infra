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

  systemd.network.links."10-uplink" = {
    matchConfig.MACAddress = "56:00:05:13:a4:8d";
    linkConfig.Name = "uplink0";
  };

  systemd.network.networks."10-uplink" = {
    matchConfig.Name = "uplink0";
    networkConfig.DHCP = "ipv4";
  };
}
