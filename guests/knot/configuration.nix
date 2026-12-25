{
  config,
  lib,
  pkgs,
  ...
}:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
  topology = import ../../modules/topology.nix;
  maintenanceSchedule = import ../../modules/maintenance-schedule.nix;
  systemdHardening = import ../../modules/systemd-hardening.nix;
  forwardZone = ./zones/odarah.org.zone;
  reverseZone = ./zones/173.184.235.15.in-addr.arpa.zone;
  acmeZone = ./zones/_acme-challenge.odarah.org.zone;
  backupDirectory = "/var/lib/knot/backup";
  dnssecHealthCheck = pkgs.writeShellScript "check-knot-dnssec-health" ''
    set -euo pipefail

    # Use --socket directly because /etc/knot/knot.conf includes a credential
    # path only mounted inside knot.service.
    for zone in odarah.org. _acme-challenge.odarah.org.; do
      ${pkgs.knot-dns}/bin/knotc --socket /run/knot/knot.sock zone-read "$zone" |
        ${pkgs.gnused}/bin/sed 's/^\[[^]]*\] //' |
        ${pkgs.ldns.examples}/bin/ldns-verify-zone -e P4D
    done
  '';

  matrixAcmeUpdateOwners = certificates.acmeUpdateOwners "nginx";
  xmppAcmeUpdateOwners = certificates.acmeUpdateOwners "prosody";
  turnAcmeUpdateOwners = certificates.acmeUpdateOwners "rtc";
in
{
  # Let knot bind port 53 without CAP_NET_BIND_SERVICE so it can run under
  # PrivateUsers = true.
  boot.kernel.sysctl."net.ipv4.ip_unprivileged_port_start" = 53;

  infra.guest.egressPolicy.users.knot = {
    services = [ "knot" ];
    mode = "reply-only";
  };

  sops = {
    secrets = {
      nginx_tsig_secret = { };
      prosody_tsig_secret = { };
      rtc_tsig_secret = { };
    };
    templates."knot-acme-tsig.conf" = {
      content = ''
        key:
          - id: nginx.
            algorithm: hmac-sha256
            secret: ${config.sops.placeholder.nginx_tsig_secret}
          - id: prosody.
            algorithm: hmac-sha256
            secret: ${config.sops.placeholder.prosody_tsig_secret}
          - id: rtc.
            algorithm: hmac-sha256
            secret: ${config.sops.placeholder.rtc_tsig_secret}
      '';
      mode = "0400";
      reloadUnits = [ "knot.service" ];
    };
  };

  services.knot = {
    enable = true;
    keyFiles = [ "/run/credentials/knot.service/knot-acme-tsig.conf" ];

    settings = {
      server = {
        listen = [
          "0.0.0.0@53"
          "::@53"
        ];
        identity = "";
        version = "";
        nsid = "";
        udp-workers = 1;
        tcp-workers = 1;
        background-workers = 1;
        tcp-idle-timeout = 10;
        tcp-io-timeout = 1000;
        tcp-max-clients = 100;
        udp-max-payload = 1232;
        edns-client-subnet = false;
        automatic-acl = false;
      };

      database.storage = "/var/lib/knot";

      log.syslog.any = "info";

      policy.odarah = {
        single-type-signing = true;
        algorithm = "ed25519";
        ksk-lifetime = 0;
        dnskey-ttl = "1h";
        zone-max-ttl = "1h";
        propagation-delay = "1h";
        rrsig-lifetime = "6d";
        rrsig-refresh = "5d";
        nsec3 = false;
        cds-cdnskey-publish = "none";
      };

      acl = {
        nginx = {
          address = [ (topology.guestAddress "nginx") ];
          key = [ "nginx." ];
          action = [ "update" ];
          update-type = [ "TXT" ];
          update-owner = "name";
          update-owner-match = "equal";
          update-owner-name = matrixAcmeUpdateOwners;
        };
        prosody = {
          address = [ (topology.guestAddress "prosody") ];
          key = [ "prosody." ];
          action = [ "update" ];
          update-type = [ "TXT" ];
          update-owner = "name";
          update-owner-match = "equal";
          update-owner-name = xmppAcmeUpdateOwners;
        };
        rtc = {
          address = [ (topology.guestAddress "rtc") ];
          key = [ "rtc." ];
          action = [ "update" ];
          update-type = [ "TXT" ];
          update-owner = "name";
          update-owner-match = "equal";
          update-owner-name = turnAcmeUpdateOwners;
        };
      };

      mod-rrl.default = {
        rate-limit = 200;
        instant-limit = 500;
        slip = 2;
        table-size = 1000000;
        log-period = 30000;
      };

      template.default = {
        semantic-checks = true;
        zonefile-sync = -1;
        zonefile-load = "difference-no-serial";
        journal-content = "all";
        serial-policy = "increment";
        global-module = [
          "mod-cookies"
          "mod-rrl/default"
        ];
      };

      zone = {
        "odarah.org." = {
          file = forwardZone;
          dnssec-signing = true;
          dnssec-policy = "odarah";
        };

        "_acme-challenge.odarah.org." = {
          file = acmeZone;
          zonefile-skip = [ "TXT" ];
          acl = [
            "nginx"
            "prosody"
            "rtc"
          ];
          dnssec-signing = true;
          dnssec-policy = "odarah";
        };

        "173.184.235.15.in-addr.arpa.".file = reverseZone;
      };
    };
  };

  infra.guest.backup = {
    enable = true;
    displayName = "Knot";
    extraUnitDeps = [ "knot.service" ];
    # knotd performs zone-backup with its own writable StateDirectory.
    # Use --socket directly because /etc/knot/knot.conf includes knot.service's credential.
    prepareCommand = ''
      ${pkgs.knot-dns}/bin/knotc --socket /run/knot/knot.sock -b -f zone-backup \
        +backupdir ${backupDirectory} \
        +zonefile \
        +journal \
        +timers \
        +kaspdb
    '';
    daily = {
      paths = [ backupDirectory ];
      inherit (maintenanceSchedule.daily.knotBackup) calendar delay;
    };
    monthly = {
      paths = [ "var/lib/knot/backup" ];
      inherit (maintenanceSchedule.monthly.knotBackup) calendar delay;
    };
  };

  systemd.services = {
    # keyFiles contain a runtime SOPS template, so the module cannot validate
    # the complete configuration in the Nix build sandbox. Validate it before
    # start.
    knot.serviceConfig =
      systemdHardening.override lib {
        PrivateUsers = true;
        # knotd attempts to pin worker threads with sched_setaffinity and handles
        # EPERM gracefully without dying to SIGSYS.
        SystemCallFilter = systemdHardening.service.SystemCallFilter ++ [ "~sched_setaffinity:EPERM" ];
      }
      // {
        LoadCredential = [
          "knot-acme-tsig.conf:${config.sops.templates."knot-acme-tsig.conf".path}"
        ];
        # knotc reload re-reads the config and its included credential file.
        RefreshOnReload = "credentials";
        ExecStartPre = "${pkgs.knot-dns}/bin/knotc --config=/etc/knot/knot.conf conf-check";
      };

    knot-dnssec-health-check = {
      wants = [ "knot.service" ];
      after = [ "knot.service" ];
      unitConfig.OnFailure = "knot-dnssec-failure-notify.service";
      serviceConfig = systemdHardening.oneshot // {
        User = "knot";
        Group = "knot";
        PrivateNetwork = true;
        PrivateUsers = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        MemoryMax = "256M";
        TasksMax = 64;
        ExecStart = dnssecHealthCheck;
      };
    };

    knot-dnssec-failure-notify.serviceConfig = systemdHardening.notification // {
      LoadCredential = [ "ntfy-topic:${config.sops.secrets.ntfy_topic.path}" ];
      ExecStart = "${pkgs.infra.notify-ntfy}/bin/notify-ntfy --topic-file %d/ntfy-topic -- \"Knot DNSSEC signing health check failed\"";
    };
  };

  systemd.timers.knot-dnssec-health-check = {
    wantedBy = [ "timers.target" ];
    timerConfig = maintenanceSchedule.mkTimerConfig {
      calendar = "*-*-* 00/6:00:00";
      delay = "1h";
      persistent = true;
    };
  };
}
