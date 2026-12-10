{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.infra.host.ctMonitor;
  maintenanceSchedule = import ../maintenance-schedule.nix;
  systemdHardening = (import ../systemd-hardening.nix).service;
  policyFile = pkgs.writeText "ct-monitor-policy.json" (
    builtins.toJSON {
      inherit (cfg) certificates;
    }
  );
  ctMonitor = pkgs.writeShellApplication {
    name = "ct-monitor";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      inetutils
      jq
      pkgs.infra.notify-ntfy
    ];
    text = builtins.readFile ./ct-monitor.sh;
  };
in
{
  options.infra.host.ctMonitor = {
    enable = lib.mkEnableOption "Certificate Transparency issuance monitoring";

    domain = lib.mkOption {
      type = lib.types.str;
      description = "Apex domain to monitor via Cert Spotter.";
    };

    initialCursor = lib.mkOption {
      type = lib.types.str;
      description = "Initial Cert Spotter issuance ID cursor when no state file exists.";
    };

    certificates = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule {
          options = {
            name = lib.mkOption { type = lib.types.str; };
            pubkeySha256 = lib.mkOption { type = lib.types.str; };
            dnsNames = lib.mkOption { type = lib.types.listOf lib.types.str; };
          };
        }
      );
      description = "Expected certificate SPKI hashes and SAN profiles.";
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets.ct_search_api_key = { };

    systemd.services.ct-monitor = {
      description = "Monitor Certificate Transparency issuances for ${cfg.domain}";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        CT_MONITOR_CURSOR_FILE = "/var/lib/ct-monitor/cursor";
        CT_MONITOR_DOMAIN = cfg.domain;
        CT_MONITOR_INITIAL_CURSOR = cfg.initialCursor;
        CT_MONITOR_POLICY_FILE = policyFile;
      };
      serviceConfig = systemdHardening // {
        Type = "oneshot";
        LoadCredential = [
          "ct-search-api-key:${config.sops.secrets.ct_search_api_key.path}"
          "ntfy-topic:${config.sops.secrets.ntfy_topic.path}"
        ];
        StateDirectory = "ct-monitor";
        StateDirectoryMode = "0700";
        TimeoutStartSec = "10m";
        ExecStart = lib.getExe ctMonitor;
      };
    };

    systemd.timers.ct-monitor = {
      description = "15-minute Certificate Transparency issuance check";
      wantedBy = [ "timers.target" ];
      timerConfig = maintenanceSchedule.mkTimerConfig {
        calendar = "*:0/15";
        delay = "15m";
      };
    };
  };
}
