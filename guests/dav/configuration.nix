{
  lib,
  ...
}:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
  topology = import ../../modules/topology.nix;
  maintenanceSchedule = import ../../modules/maintenance-schedule.nix;
  systemdHardening = import ../../modules/systemd-hardening.nix;
  privateAddress = topology.guestAddress "dav";
  nginxAddress = topology.guestAddress "nginx";
  stateDirectory = "/var/lib/rustical";
  databasePath = "${stateDirectory}/db.sqlite3";
in
{
  # nginx dispatches this source IP and SNI to its push publication endpoint.
  # Keep the public hostname for SNI and certificate verification.
  networking.hosts.${nginxAddress} = [ certificates.pushEndpointHost ];

  users.groups.rustical = { };
  users.users.rustical = {
    isSystemUser = true;
    group = "rustical";
  };

  infra.guest.egressPolicy.users.rustical = {
    services = [ "rustical" ];
    mode = "reply-only";
    extraRules = [ "ip daddr ${nginxAddress} tcp dport 443 counter accept" ];
  };

  services.rustical = {
    enable = true;
    settings = {
      data_store.sqlite.db_url = databasePath;
      http = {
        bind = "${privateAddress}:4000";
        payload_limit_mb = 100;
      };
      frontend = {
        enabled = false;
        allow_password_login = false;
      };
      dav_push.enabled = true;
      nextcloud_login.enabled = false;
    };
  };

  systemd.services.rustical = {
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    serviceConfig =
      systemdHardening.override lib {
        DynamicUser = false;
        RuntimeDirectory = "";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
        ];
      }
      // {
        User = "rustical";
        Group = "rustical";
        RestartSec = "5s";
      };
  };

  infra.guest.backup = {
    enable = true;
    displayName = "RustiCal";
    lock = {
      mode = "stop-service";
      unit = "rustical.service";
    };
    daily = {
      paths = [ stateDirectory ];
      inherit (maintenanceSchedule.daily.davBackup) calendar delay;
    };
    monthly = {
      directory = stateDirectory;
      paths = [ "." ];
      inherit (maintenanceSchedule.monthly.davBackup) calendar delay;
    };
  };
}
