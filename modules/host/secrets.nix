{
  config,
  configurationName,
  lib,
  ...
}:

let
  cfg = config.infra.host.secrets;
  sopsHelper = import ../sops.nix { inherit lib; };
  hostSops = sopsHelper.mkSopsConfig {
    label = "host ${configurationName}";
    secretDir = ../../secrets/hosts/${configurationName};
    secretDirLabel = "secrets/hosts/${configurationName}";
  };
in
{
  options.infra.host.secrets = {
    enableHealthchecks = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether host-health-monitor pings a Healthchecks URL from SOPS secrets.";
    };
  };

  config = {
    inherit (hostSops) assertions;

    sops = hostSops.sops // {
      secrets = {
        ntfy_topic = { };
        me_password_hash = {
          neededForUsers = true;
          restartUnits = [ "userborn.service" ];
        };
      }
      // lib.optionalAttrs cfg.enableHealthchecks {
        healthchecks_ping_url = { };
      };
    };
  };
}
