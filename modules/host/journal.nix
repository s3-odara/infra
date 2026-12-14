{ lib, pkgs, ... }:

let
  maintenanceSchedule = import ../maintenance-schedule.nix;
  systemdHardening = (import ../systemd-hardening.nix).service;
  journalVacuum = pkgs.writeShellApplication {
    name = "guest-journal-vacuum";
    runtimeInputs = with pkgs; [ systemd ];
    text = ''
      journalctl --directory=/var/log/journal/remote \
        --vacuum-time=14d \
        --vacuum-size=200M
    '';
  };
in
{
  services.journald.remote = {
    enable = true;
    output = "/var/log/journal/remote/";
    settings.Remote = {
      MaxUse = "200M";
      MaxFileSize = "10M";
      SplitMode = "host";
    };
  };

  systemd.services.systemd-journal-remote.serviceConfig = systemdHardening // {
    MemoryMax = "256M";
    TasksMax = 64;
  };

  systemd.sockets.systemd-journal-remote = {
    # Incus creates the bridge asynchronously; wait for the device before
    # binding the socket and stop it if the bridge disappears.
    # Incus starts after basic.target, so this late socket must not inherit
    # Before=sockets.target. Keep the shutdown dependencies explicitly.
    unitConfig.DefaultDependencies = false;
    before = [ "shutdown.target" ];
    conflicts = [ "shutdown.target" ];
    after = [
      "incus.service"
      "sys-subsystem-net-devices-incusbr0.device"
    ];
    requires = [ "incus.service" ];
    bindsTo = [ "sys-subsystem-net-devices-incusbr0.device" ];
    partOf = [ "incus.service" ];
    wantedBy = [ "sys-subsystem-net-devices-incusbr0.device" ];
    socketConfig = {
      BindToDevice = "incusbr0";
      # Reset upstream's dual-stack ListenStream=19532 so the socket stays IPv4-only
      # on IPv6-disabled hosts (avoiding IPv4-mapped IPv6 addresses in AppArmor).
      ListenStream = [
        ""
        "0.0.0.0:19532"
      ];
    };
  };
  networking.firewall.interfaces.incusbr0.allowedTCPPorts = [ 19532 ];

  systemd.services.guest-journal-vacuum = {
    description = "Expire archived remote guest journals";
    serviceConfig = systemdHardening // {
      Type = "oneshot";
      User = "systemd-journal-remote";
      Group = "systemd-journal-remote";
      ExecStart = lib.getExe journalVacuum;
      ReadWritePaths = [ "/var/log/journal/remote" ];
    };
  };
  systemd.timers.guest-journal-vacuum = {
    description = "Daily remote guest journal retention";
    wantedBy = [ "timers.target" ];
    timerConfig = maintenanceSchedule.mkTimerConfig maintenanceSchedule.daily.guestJournalVacuum;
  };
}
