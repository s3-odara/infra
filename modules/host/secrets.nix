{
  config,
  configurationName,
  lib,
  ...
}:

let
  cfg = config.infra.host.secrets;
  secretSource = ../../secrets/hosts/${configurationName}/secrets.sops.yaml;
in
{
  options.infra.host.secrets = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = builtins.pathExists secretSource;
      description = "Whether this host has an encrypted SOPS secrets file.";
    };

    enableHealthchecks = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether host-health-monitor pings a Healthchecks URL from SOPS secrets.";
    };
  };

  config = lib.mkIf cfg.enable {
    sops = {
      defaultSopsFile = secretSource;
      age = {
        keyFile = "/var/lib/sops-nix/key.txt";
        sshKeyPaths = [ ];
      };
      gnupg.sshKeyPaths = [ ];

      secrets = {
        ntfy_topic = { };
      }
      // lib.optionalAttrs cfg.enableHealthchecks {
        healthchecks_ping_url = { };
      };
    };
  };
}
