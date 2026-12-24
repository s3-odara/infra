{
  config,
  lib,
  pkgs,
  ...
}:

let
  journalRemotePort = config.services.journald.remote.port;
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
    # The base unit already sets PrivateNetwork=yes and receives the TCP
    # listener over socket activation; reset its RestrictAddressFamilies list.
    RestrictAddressFamilies = [
      ""
      "AF_UNIX"
    ];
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
    wantedBy = lib.mkForce [ "sys-subsystem-net-devices-incusbr0.device" ];
    # Override services.journald.remote's dual-stack listenStreams; incusbr0
    # carries IPv4-only guest journal uploads (avoiding IPv4-mapped IPv6).
    listenStreams = lib.mkForce [
      ""
      "0.0.0.0:${toString journalRemotePort}"
    ];
    socketConfig.BindToDevice = "incusbr0";
  };
  networking.firewall.interfaces.incusbr0.allowedTCPPorts = [ journalRemotePort ];

  systemd.services.guest-journal-vacuum = {
    description = "Expire archived remote guest journals";
    serviceConfig = systemdHardening // {
      Type = "oneshot";
      User = "systemd-journal-remote";
      Group = "systemd-journal-remote";
      ExecStart = lib.getExe journalVacuum;
      PrivateNetwork = true;
      ReadWritePaths = [ "/var/log/journal/remote" ];
      RestrictAddressFamilies = "none";
    };
  };
  systemd.timers.guest-journal-vacuum = {
    description = "Daily remote guest journal retention";
    wantedBy = [ "timers.target" ];
    timerConfig = maintenanceSchedule.mkTimerConfig maintenanceSchedule.daily.guestJournalVacuum;
  };
}
