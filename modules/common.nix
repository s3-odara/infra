{
  configurationName,
  lib,
  ...
}:

let
  maintenanceSchedule = import ./maintenance-schedule.nix;
in
{
  imports = [
    ./cachix.nix
    ./service-hardening.nix
  ];

  # Keep users, Nix channels, and /tmp strictly declarative.
  users.mutableUsers = false;
  users.allowNoPasswordLogin = true;
  services.userborn.enable = true;
  nix.channel.enable = false;
  # nix.channel.enable = false leaves pre-existing channel state from base images,
  # causing switch warnings and pinning old channel stores from GC.
  systemd.tmpfiles.rules = [
    "r /root/.nix-channels - - - - -"
    "R /root/.nix-defexpr/channels - - - - -"
    "R /nix/var/nix/profiles/per-user/root/channels* - - - - -"
  ];
  boot.tmp.cleanOnBoot = true;

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    # Fetch even trivial system derivations from caches; never build on hosts or guests.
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
  systemd.timers.nix-gc.timerConfig = {
    FixedRandomDelay = true;
    AccuracySec = "1s";
  };

  system.autoUpgrade = {
    enable = true;
    flake = "github:s3-odara/infra#${configurationName}";
    upgrade = false;
    fixedRandomDelay = true;
    persistent = false;
  };
  systemd.timers.nixos-upgrade.timerConfig.AccuracySec = "1s";

  services.fstrim.enable = false;

  services.journald.settings.Journal = {
    SystemMaxUse = "200M";
    MaxFileSec = "1day";
    MaxRetentionSec = "14day";
  };

  system.stateVersion = lib.mkDefault "26.05";
}
