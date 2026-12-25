{
  config,
  lib,
  pkgs,
  ...
}:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
  topology = import ../../modules/topology.nix;
  hardening = import ../../modules/systemd-hardening.nix;
  endpointHost = certificates.pushEndpointHost;
  pushAddress = topology.guestAddress "push";
  nginxAddress = topology.guestAddress "nginx";
  dbDsn = "redis://127.0.0.1:6379/";
  # Temporary workaround until nixpkgs disables pythonMetadataCheckPhase for autopush-rs's fernet_key.
  autopushPackage = pkgs.autopush-rs.override {
    python3Packages = pkgs.python3Packages // {
      buildPythonApplication =
        args: pkgs.python3Packages.buildPythonApplication (args // { dontCheckPythonMetadata = true; });
    };
  };
  gatewayPackage = pkgs.common-proxies;
  gatewayConfig = (pkgs.formats.toml { }).generate "matrix-push-gateway.toml" {
    ListenAddr = "${pushAddress}:8083";
    Gateway = {
      Matrix.Enabled = true;
      AllowedHosts = [ endpointHost ];
    };
  };
  pushUnit = name: {
    description = "Autopush ${name}";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    requires = [ "redis-push.service" ];
    after = [
      "network-online.target"
      "redis-push.service"
    ];
    serviceConfig = hardening.service // {
      User = name;
      Restart = "on-failure";
      RestartSec = "5s";
      EnvironmentFile = config.sops.templates."${name}.env".path;
      ExecStart = "${autopushPackage}/bin/${name}";
      RestrictAddressFamilies = [ "AF_INET" ];
    };
  };
in
{
  system.build = {
    autopush = autopushPackage;
    matrixPushGateway = gatewayPackage;
  };

  # nginx restricts this source IP to the push endpoint SNI.
  # Keep the public hostname for SNI and certificate verification.
  networking.hosts.${nginxAddress} = [ endpointHost ];

  services.redis = {
    package = pkgs.valkey;
    # Incus guests cannot set this host-wide sysctl.
    vmOverCommit = false;
    servers.push = {
      enable = true;
      bind = "127.0.0.1";
      port = 6379;
      unixSocket = null;
      appendOnly = true;
      appendFsync = "everysec";
      settings = {
        maxmemory = "256mb";
        maxmemory-policy = "noeviction";
      };
    };
  };

  # Autoconnect binds the internal router on all IPv4 addresses upstream.
  networking.nftables = {
    enable = true;
    tables.autopush-router = {
      family = "inet";
      content = ''
        chain input {
          type filter hook input priority filter; policy accept;
          iifname != "lo" tcp dport 8081 counter drop
        }
      '';
    };
  };

  users.groups.autopush = { };
  users.users = lib.genAttrs [ "autoconnect" "autoendpoint" "matrix-push-gateway" ] (_: {
    isSystemUser = true;
    group = "autopush";
  });

  sops.secrets = {
    autopush_fernet_key = { };
    autopush_auth_key = { };
  };
  sops.templates = {
    "autoconnect.env" = {
      content = ''
        AUTOCONNECT__CRYPTO_KEYS=[${config.sops.placeholder.autopush_fernet_key}]
      '';
      restartUnits = [ "autoconnect.service" ];
    };
    "autoendpoint.env" = {
      content = ''
        AUTOEND__CRYPTO_KEYS=[${config.sops.placeholder.autopush_fernet_key}]
        AUTOEND__AUTH_KEYS=[${config.sops.placeholder.autopush_auth_key}]
      '';
      restartUnits = [ "autoendpoint.service" ];
    };
  };

  infra.guest.egressPolicy.users = {
    autoconnect = {
      services = [ "autoconnect" ];
      mode = "reply-only";
      extraRules = [ "ip daddr 127.0.0.1 tcp dport 6379 counter accept" ];
    };
    autoendpoint = {
      services = [ "autoendpoint" ];
      mode = "reply-only";
      extraRules = [ "ip daddr 127.0.0.1 tcp dport { 6379, 8081 } counter accept" ];
    };
    matrix-push-gateway = {
      services = [ "matrix-push-gateway" ];
      mode = "reply-only";
      extraRules = [ "ip daddr ${nginxAddress} tcp dport 443 counter accept" ];
    };
  };

  systemd.services = {
    redis-push.serviceConfig = hardening.override lib {
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
      ];
    };

    autoconnect = pushUnit "autoconnect" // {
      environment = {
        AUTOCONNECT__DB_DSN = dbDsn;
        AUTOCONNECT__PORT = "8080";
        AUTOCONNECT__ROUTER_HOSTNAME = "127.0.0.1";
        AUTOCONNECT__ROUTER_PORT = "8081";
        AUTOCONNECT__ENDPOINT_HOSTNAME = endpointHost;
        AUTOCONNECT__ENDPOINT_PORT = "443";
        AUTOCONNECT__ENDPOINT_SCHEME = "https";
      };
    };
    autoendpoint = pushUnit "autoendpoint" // {
      environment = {
        AUTOEND__DB_DSN = dbDsn;
        AUTOEND__HOST = pushAddress;
        AUTOEND__PORT = "8082";
        AUTOEND__ENDPOINT_URL = "https://${endpointHost}";
      };
    };
    matrix-push-gateway = {
      description = "Matrix to UnifiedPush gateway for Autopush";
      wantedBy = [ "multi-user.target" ];
      wants = [
        "network-online.target"
        "autoendpoint.service"
      ];
      after = [
        "network-online.target"
        "autoendpoint.service"
      ];
      serviceConfig = hardening.service // {
        User = "matrix-push-gateway";
        ExecStart = "${lib.getExe gatewayPackage} -c ${gatewayConfig}";
        Restart = "on-failure";
        RestartSec = "5s";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
        ];
      };
    };
  };
}
