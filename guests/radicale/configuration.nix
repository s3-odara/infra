{
  config,
  pkgs,
  ...
}:

let
  topology = import ../../modules/topology.nix;
  maintenanceSchedule = import ../../modules/maintenance-schedule.nix;
  privateAddress = topology.guestAddress "radicale";
  collectionsDirectory = "/var/lib/radicale/collections";
in
{
  infra.guest.egressPolicy.users.radicale = {
    services = [ "radicale" ];
    mode = "reply-only";
  };

  services.radicale = {
    enable = true;
    settings = {
      server = {
        hosts = [ "${privateAddress}:5232" ];
        max_connections = 20;
        max_content_length = 100000000;
      };
      auth = {
        type = "htpasswd";
        htpasswd_filename = "/run/credentials/radicale.service/htpasswd";
        htpasswd_encryption = "bcrypt";
      };
      rights.type = "owner_only";
      sharing.type = "none";
      storage.filesystem_folder = collectionsDirectory;
    };
  };

  systemd.services.radicale = {
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "sops-nix.service"
    ];
    # Create the storage lock as radicale, even before the first DAV request.
    preStart = ''
      ${pkgs.coreutils}/bin/touch ${collectionsDirectory}/.Radicale.lock
    '';
    serviceConfig = {
      LoadCredential = [
        "htpasswd:${config.sops.secrets.radicale_htpasswd.path}"
      ];
      Restart = "on-failure";
      RestartSec = "5s";
    };
  };

  sops.secrets.radicale_htpasswd = {
    mode = "0400";
    restartUnits = [ "radicale.service" ];
  };

  infra.guest.backup = {
    enable = true;
    displayName = "Radicale";
    lock = {
      mode = "shared-file";
      path = "${collectionsDirectory}/.Radicale.lock";
    };
    daily = {
      paths = [ collectionsDirectory ];
      exclude = [
        "${collectionsDirectory}/.Radicale.lock"
        "**/.Radicale.cache"
        "**/.Radicale.tmp-*"
      ];
      inherit (maintenanceSchedule.daily.radicaleBackup) calendar delay;
    };
    monthly = {
      directory = collectionsDirectory;
      paths = [ "." ];
      excludes = [
        "./.Radicale.lock"
        ".Radicale.cache"
        ".Radicale.tmp-*"
      ];
      inherit (maintenanceSchedule.monthly.radicaleBackup) calendar delay;
    };
  };
}
