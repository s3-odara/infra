{ ... }:

{
  # ConoHa presents this VPS through legacy SeaBIOS, not UEFI.
  infra.host.disko = {
    device = "/dev/vda";
    bootMode = "bios";
  };

  infra.host.kernel = {
    configfile = ./kernel.config;
    requiredPlatformBuiltins = [
      "HW_RANDOM_VIRTIO"
      "VIRTIO_BLK"
      "VIRTIO_CONSOLE"
    ];
  };

  systemd.network.links."10-uplink" = {
    matchConfig.MACAddress = "fa:16:3e:7e:a8:02";
    linkConfig.Name = "uplink0";
  };

  systemd.network.networks."10-uplink" = {
    matchConfig.Name = "uplink0";
    networkConfig = {
      Address = "133.117.77.64/23";
      Gateway = "133.117.76.1";
    };
  };
}
