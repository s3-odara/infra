{
  config,
  guestName,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.infra.guest.acme;
  systemdHardening = import ../systemd-hardening.nix;
  topology = import ../topology.nix;
  acmeDnsEnvironment = pkgs.writeText "acme-rfc2136-${cfg.tsigKey}.env" ''
    DNSUPDATE_NAMESERVER=${topology.guestAddress "knot"}:53
    DNSUPDATE_TSIG_KEY=${cfg.tsigKey}.
    DNSUPDATE_TSIG_ALGORITHM=hmac-sha256.
    DNSUPDATE_TTL=60
    DNSUPDATE_SEQUENCE_INTERVAL=2
    DNSUPDATE_ZONES=_acme-challenge.odarah.org.
  '';
in
{
  options.infra.guest.acme = {
    enable = lib.mkEnableOption "ACME short-lived certificate issuance via Knot RFC2136";

    domain = lib.mkOption {
      type = lib.types.str;
      description = "Primary certificate domain name.";
    };

    extraDomainNames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional SAN domain names.";
    };

    tsigKey = lib.mkOption {
      type = lib.types.str;
      default = guestName;
      description = "Knot TSIG key name without trailing dot.";
    };

    tsigSecretName = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.tsigKey}_tsig_secret";
      description = "SOPS secret name holding the TSIG secret.";
    };

    consumer = lib.mkOption {
      type = lib.types.str;
      description = "Systemd service name (without .service) receiving tls-cert/tls-key credentials and reloaded on renewal.";
    };

    serviceLabel = lib.mkOption {
      type = lib.types.str;
      description = "Service label used in failure notification messages.";
    };

    webroot = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional webroot override (null disables HTTP-01 webroot).";
    };
  };

  config = lib.mkIf cfg.enable {
    sops.secrets = {
      ${cfg.tsigSecretName} = { };
      ntfy_topic = { };
    };

    security.acme = {
      acceptTerms = true;
      defaults.email = "hostmaster@s3-odara.net";
      certs.${cfg.domain} = {
        inherit (cfg) extraDomainNames webroot;
        reloadServices = [ "${cfg.consumer}.service" ];
        dnsProvider = "rfc2136";
        environmentFile = acmeDnsEnvironment;
        credentialFiles.DNSUPDATE_TSIG_SECRET_FILE = config.sops.secrets.${cfg.tsigSecretName}.path;
        profile = "shortlived";
        extraLegoRenewFlags = [ "--reuse-key" ];
        renewInterval = "*-*-* 00,06,12,18:00:00";
        renewJitter = "1h";
      };
    };

    systemd.services.${cfg.consumer} = {
      after = [ "acme-${cfg.domain}.service" ];
      serviceConfig = {
        LoadCredential = [
          "tls-cert:/var/lib/acme/${cfg.domain}/fullchain.pem"
          "tls-key:/var/lib/acme/${cfg.domain}/key.pem"
        ];
        RefreshOnReload = "credentials";
      };
    };

    systemd.timers."acme-renew-${cfg.domain}".timerConfig.AccuracySec = lib.mkForce "1s";
    systemd.services."acme-order-renew-${cfg.domain}" = {
      serviceConfig =
        systemdHardening.override lib {
          InaccessiblePaths = lib.remove "-/var/lib/acme" systemdHardening.service.InaccessiblePaths;
          RestrictAddressFamilies = systemdHardening.service.RestrictAddressFamilies ++ [ "AF_NETLINK" ];
          StateDirectoryMode = "0750";
          UMask = "0022";
          SystemCallFilter = systemdHardening.service.SystemCallFilter ++ [ "@chown" ];
        }
        // {
          Restart = "on-failure";
          RestartSteps = 4;
          RestartMaxDelaySec = "6h";
          LoadCredential = [ "ntfy-topic:${config.sops.secrets.ntfy_topic.path}" ];
          ExecStopPost = pkgs.writeShellScript "notify-acme-failure-${cfg.serviceLabel}" ''
            if [ "$SERVICE_RESULT" != "success" ]; then
              ${pkgs.infra.notify-ntfy}/bin/notify-ntfy \
                --topic-file "$CREDENTIALS_DIRECTORY/ntfy-topic" \
                -- "TLS certificate renewal failed for ${cfg.serviceLabel} (${cfg.domain})." || true
            fi
          '';
        };

      unitConfig.StartLimitIntervalSec = 0;
    };
  };
}
