{
  config,
  lib,
  pkgs,
  ...
}:

let
  maintenanceSchedule = import ../maintenance-schedule.nix;
  systemdHardening = (import ../systemd-hardening.nix).service;
  secretsCfg = config.infra.host.secrets;
  monitorEnvironment = {
    # Avoid the inaccessible root-owned client config with ProtectHome enabled.
    INCUS_CONF = "/run/host-monitor-incus";
  };
  storageMonitor = pkgs.writeShellApplication {
    name = "host-storage-monitor";
    runtimeInputs = with pkgs; [
      pkgs.infra.btrfs-root-usage
      coreutils
      gawk
      incus
      inetutils
      jq
      pkgs.infra.notify-ntfy
    ];
    text = builtins.readFile ./storage-monitor.sh;
  };
  healthMonitor = pkgs.writeShellApplication {
    name = "host-health-monitor";
    runtimeInputs = with pkgs; [
      chrony
      coreutils
      curl
      gawk
      gnugrep
      incus
      inetutils
      pkgs.infra.notify-ntfy
      systemd
    ];
    text = builtins.readFile ./health-monitor.sh;
  };
in
{
  config = lib.mkIf secretsCfg.enable {
    systemd.services.host-storage-monitor = {
      description = "Check host and Incus container storage usage";
      after = [ "incus.service" ];
      requires = [ "incus.service" ];
      environment = monitorEnvironment;
      serviceConfig = systemdHardening // {
        Type = "oneshot";
        LoadCredential = [ "ntfy-topic:${config.sops.secrets.ntfy_topic.path}" ];
        ExecStart = lib.getExe storageMonitor;
      };
    };

    systemd.timers.host-storage-monitor = {
      description = "Daily host and Incus container storage usage check";
      wantedBy = [ "timers.target" ];
      timerConfig = maintenanceSchedule.mkTimerConfig (
        maintenanceSchedule.daily.hostStorageMonitor // { persistent = true; }
      );
    };

    systemd.services.host-health-monitor = {
      description = "Check Incus container states, kernel health, and audit events";
      after = [ "incus.service" ];
      requires = [ "incus.service" ];
      environment = monitorEnvironment // {
        AUDIT_ALERTS_AWK = ./audit-alerts.awk;
      };
      serviceConfig = systemdHardening // {
        Type = "oneshot";
        LoadCredential = [
          "ntfy-topic:${config.sops.secrets.ntfy_topic.path}"
        ]
        ++ lib.optional secretsCfg.enableHealthchecks "healthchecks-ping-url:${config.sops.secrets.healthchecks_ping_url.path}";
        ExecStart = lib.getExe healthMonitor;
        StateDirectory = "host-health-monitor";
        SupplementaryGroups = [
          "chrony"
          "systemd-journal"
        ];
      };
    };

    systemd.timers.host-health-monitor = {
      description = "15-minute host health check";
      wantedBy = [ "timers.target" ];
      timerConfig = maintenanceSchedule.mkTimerConfig {
        calendar = "*:0/15";
        delay = "15m";
      };
    };
  };
}
