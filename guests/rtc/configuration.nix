{
  config,
  lib,
  pkgs,
  ...
}:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
  topology = import ../../modules/topology.nix;
  privateAddress = topology.guestAddress "rtc";
  turnHost = certificates.profiles.rtc.domain;
  livekitApiKey = "tuwunel";
in
{
  imports = [ ./eturnal.nix ];

  services.livekit = {
    enable = true;
    package = pkgs.livekit;
    keyFile = config.sops.templates."livekit-key-file".path;
    openFirewall = false;
    redis.createLocally = false;
    settings = {
      port = 7880;
      bind_addresses = [ privateAddress ];
      rtc = {
        tcp_port = 7881;
        port_range_start = 50100;
        port_range_end = 50200;
        use_external_ip = true;
        external_ip_only = true;
        enable_loopback_candidate = false;
        turn_servers = [
          {
            host = turnHost;
            port = 3478;
            protocol = "udp";
            secret_file = "/run/credentials/livekit.service/turn-secret";
          }
          {
            host = turnHost;
            port = 443;
            protocol = "tls";
            secret_file = "/run/credentials/livekit.service/turn-secret";
          }
        ];
      };
      room.auto_create = false;
      webhook = {
        api_key = livekitApiKey;
        urls = [ "http://${topology.guestAddress "tuwunel"}:8008/_tuwunel/livekit/webhook" ];
      };
    };
  };

  systemd.services.livekit.serviceConfig = {
    CapabilityBoundingSet = "";
    NoNewPrivileges = true;
    ProtectProc = "invisible";
    ProtectSystem = "strict";
    LoadCredential = [
      "turn-secret:${config.sops.secrets.turn_external_secret.path}"
    ];
  };

  infra.guest.acme = {
    enable = true;
    inherit (certificates.profiles.rtc) domain extraDomainNames;
    # Refresh the systemd TLS credentials before eturnal reloads its PEM file.
    reloadServices = [ "eturnal.service" ];
    serviceLabel = "turn";
  };

  sops = {
    secrets = {
      livekit_api_secret = { };
      turn_external_secret.restartUnits = [
        "eturnal.service"
        "livekit.service"
      ];
    };
    templates."livekit-key-file" = {
      content = "${livekitApiKey}: ${config.sops.placeholder.livekit_api_secret}\n";
      owner = "root";
      group = "root";
      mode = "0400";
      restartUnits = [ "livekit.service" ];
    };
  };
}
