{ configurationName, pkgs, ... }:

let
  maintenanceSchedule = import ../maintenance-schedule.nix;
  journalUpload = pkgs.writeShellScript "guest-journal-upload" ''
    route=$(${pkgs.iproute2}/bin/ip -4 route show default)
    set -- $route
    gateway=
    while [ "$#" -gt 1 ]; do
      if [ "$1" = via ]; then
        gateway=$2
        break
      fi
      shift
    done
    if [ -z "$gateway" ]; then
      echo "guest-journal-upload: default IPv4 gateway not found" >&2
      exit 1
    fi
    exec ${pkgs.systemd}/lib/systemd/systemd-journal-upload \
      --save-state \
      --url="http://$gateway:19532"
  '';
in
{
  imports = [
    ../cachix.nix
    ./secrets.nix
  ];

  # The Incus network does not provide IPv6 connectivity to guests.
  networking.enableIPv6 = false;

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
  systemd.timers.nixos-upgrade.timerConfig.AccuracySec = "1s";

  # Keep users, Nix channels, and /tmp strictly declarative.
  # Guests are managed exclusively via `incus exec` with no login accounts.
  users.mutableUsers = false;
  users.allowNoPasswordLogin = true;
  nix.channel.enable = false;
  boot.tmp.cleanOnBoot = true;

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # Fetch even trivial system derivations from caches; never build in guests.
    always-allow-substitutes = true;
    auto-optimise-store = true;
    max-jobs = 0;
  };

  nix.gc = {
    automatic = true;
    dates = maintenanceSchedule.daily.nixGc.calendar;
    randomizedDelaySec = maintenanceSchedule.daily.nixGc.delay;
    persistent = false;
    options = "--delete-older-than 3d";
  };

  # Keep each guest's GC at a stable offset within the delay window.
  systemd.timers.nix-gc.timerConfig = {
    FixedRandomDelay = true;
    AccuracySec = "1s";
  };

  # Container root filesystems are Btrfs subvolumes trimmed by the host.
  services.fstrim.enable = false;
  systemd.timers.logrotate.timerConfig = {
    Persistent = false;
    RandomizedDelaySec = "1h";
    FixedRandomDelay = true;
    AccuracySec = "1s";
  };

  services.journald = {
    settings.Journal = {
      SystemMaxUse = "200M";
      MaxFileSec = "1day";
      MaxRetentionSec = "14day";
    };
    upload = {
      enable = true;
      # The command-line URL below is resolved from the runtime default route.
      settings.Upload.URL = "http://127.0.0.1:19532";
    };
  };

  systemd.services.systemd-journal-upload = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      ExecStart = [
        ""
        journalUpload
      ];
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateTmp = true;
      ProtectClock = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      RestrictRealtime = true;
      RestrictNamespaces = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
      ];
      UMask = "0077";
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_NETLINK"
      ];
    };
  };
}
