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

  infra.host.uplink.macAddress = "fa:16:3e:7e:a8:02";
}
