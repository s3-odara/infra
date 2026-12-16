{ lib, ... }:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
in
{
  # OVH currently presents this VPS through legacy BIOS, not UEFI.
  infra.host.disko = {
    device = "/dev/sda";
    bootMode = "bios";
  };

  infra.host.kernel = {
    configfile = ./kernel.config;
    requiredPlatformBuiltins = [
      "BLK_DEV_SD"
      "SCSI"
      "SCSI_VIRTIO"
      "VIRTIO_CONSOLE"
    ];
  };

  infra.host.uplink.macAddress = "fa:16:3e:f0:bc:d0";

  infra.host.secrets.enableHealthchecks = true;

  infra.host.ctMonitor = {
    enable = true;
    domain = certificates.apex;
    initialCursor = "16955548675";
    certificates = certificates.ctMonitorCertificates;
  };
}
