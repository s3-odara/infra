{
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
    ./egress-policy.nix
    ./secrets.nix
  ];

  networking = {
    hostName = lib.mkDefault guestName;
    useDHCP = lib.mkDefault true;
    firewall.enable = lib.mkDefault false;
    enableIPv6 = true;
    # Keep the resolver at the IPv4 bridge gateway, as expected by the UID
    # egress policies. It can still return AAAA records over IPv4.
    # Without waiting for IPv4, network-online can precede DNS setup.
    dhcpcd.wait = lib.mkDefault "ipv4";
    dhcpcd.extraConfig = ''
      nooption dhcp6_name_servers,dhcp6_domain_search
      nooption nd_rdnss,nd_dnssl
    '';
  };

  # Nix may need Git to fetch git-based sources while evaluating a remote flake.
  environment.systemPackages = [ pkgs.gitMinimal ];

  boot.isContainer = true;
  # Incus guests are managed through incus exec and have no usable /dev/console.
  systemd.services.console-getty.enable = false;
  # Guests log to journald (uploaded to the host) or rotate their own access
  # logs (Caddy) and do not run sshd/getty, so logrotate is unnecessary.
  services.logrotate.enable = false;
  # Use only the init update from lxc-container.nix; the rest is for building LXC images.
  system.build.installBootLoader = pkgs.writeShellScript "install-lxc-init" ''
    ${pkgs.coreutils}/bin/ln -fs "$1/init" /sbin/init
  '';

  system.autoUpgrade = {
    dates = maintenanceSchedule.daily.guestUpgrade.calendar;
    randomizedDelaySec = maintenanceSchedule.daily.guestUpgrade.delay;
  };

  services.journald.upload = {
    enable = true;
    settings.Upload.URL = "http://${topology.gateway_ipv4}:19532";
  };

  systemd.services.systemd-journal-upload = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = systemdHardening.service // {
      # Reset the base unit's RestrictAddressFamilies list before narrowing it.
      RestrictAddressFamilies = [
        ""
        "AF_UNIX"
        "AF_INET"
      ];
    };
  };
}
