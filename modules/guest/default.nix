{
  configurationName,
  guestName,
  lib,
  pkgs,
  ...
}:

let
  maintenanceSchedule = import ../maintenance-schedule.nix;
  systemdHardening = import ../systemd-hardening.nix;
  topology = import ../topology.nix;
in
{
  imports = [
    ../common.nix
    ./acme-rfc2136.nix
    ./backup.nix
    ./secrets.nix
  ];

  networking = {
    hostName = lib.mkDefault guestName;
    useDHCP = lib.mkDefault true;
    firewall.enable = lib.mkDefault false;
    # The Incus network does not provide IPv6 connectivity to guests.
    enableIPv6 = false;
  };

  # Nix may need Git to fetch git-based sources while evaluating a remote flake.
  environment.systemPackages = [ pkgs.gitMinimal ];

  boot.isContainer = true;
  # Incus guests are managed through incus exec and have no usable /dev/console.
  systemd.services.console-getty.enable = false;
  # Use only the init update from lxc-container.nix; the rest is for building LXC images.
  system.build.installBootLoader = pkgs.writeShellScript "install-lxc-init" ''
    ${pkgs.coreutils}/bin/ln -fs "$1/init" /sbin/init
  '';

  system.autoUpgrade = {
    enable = true;
    dates = maintenanceSchedule.daily.guestUpgrade.calendar;
    flake = "github:s3-odara/infra#${configurationName}";
    upgrade = false;
    allowReboot = false;
    randomizedDelaySec = maintenanceSchedule.daily.guestUpgrade.delay;
    fixedRandomDelay = true;
    persistent = false;
  };

  services.journald.upload = {
    enable = true;
    settings.Upload.URL = "http://${topology.gateway_ipv4}:19532";
  };

  systemd.services.systemd-journal-upload = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = systemdHardening.service // {
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
      ];
    };
  };
}
