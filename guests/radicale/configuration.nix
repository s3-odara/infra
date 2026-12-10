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
  networking.nftables = {
    enable = true;
    flushRuleset = false;
    tables.radicale-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          meta skuid "radicale" ct direction reply counter accept
          meta skuid "radicale" counter reject with icmpx type admin-prohibited
        }
      '';
    };
    preCheckRuleset = ''
      substituteInPlace ruleset.conf \
        --replace-fail 'meta skuid "radicale"' 'meta skuid 65534'
    '';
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
    bindsTo = [ "nftables.service" ];
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "nftables.service"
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
