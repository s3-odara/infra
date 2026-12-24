{
  config,
  hostName,
  lib,
  pkgs,
  ...
}:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
  topology = import ../../modules/topology.nix;
  systemdHardening = import ../../modules/systemd-hardening.nix;
  privateAddress = topology.guestAddress "rtc";
  privateAddressIPv6 = topology.guestAddressIPv6 "rtc";
  inherit (topology.guests.rtc.public_udp_port_ranges) relay media;
  portRange = range: "${toString range.start}-${toString range.end}";
  host = topology.hosts.${hostName};
  turnHost = certificates.profiles.rtc.domain;
  livekitApiKey = "tuwunel";
in
{
  imports = [ ./eturnal.nix ];

  # eturnal binds the dedicated DHCPv6 address, not the IPv6 wildcard.
  networking.dhcpcd.wait = "both";

  infra.guest.egressPolicy.users = {
    livekit = {
      services = [ "livekit" ];
      mode = "public-ip";
      extraRules = [
        "ip daddr ${topology.guestAddress "tuwunel"} tcp dport 8008 counter accept"
      ];
    };
    eturnal = {
      services = [ "eturnal" ];
      mode = "public-ip";
      extraRules = [
        # Allow eturnalctl reload/stop over the local Erlang distribution port.
        "ip daddr 127.0.0.1 tcp dport { 3470, 4369 } counter accept"
        # Relay directly to LiveKit within this guest, without host hairpin NAT.
        ''oifname "lo" ip daddr ${privateAddress} udp sport ${portRange relay} udp dport ${portRange media} counter accept''
        ''oifname "lo" ip6 daddr ${privateAddressIPv6} udp sport ${portRange relay} udp dport ${portRange media} counter accept''
      ];
    };
  };

  users.groups.livekit = { };
  users.users.livekit = {
    isSystemUser = true;
    group = "livekit";
  };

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
        port_range_start = media.start;
        port_range_end = media.end;
        # Advertise the same public address(es) as the Incus forwards.
        use_external_ip = false;
        node_ip = "${host.public_ipv4},${host.public_ipv6}";
        external_ip_only = true;
        # Keep the public candidates and add the private candidates for local TURN.
        advertise_internal_ip = true;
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

  systemd.services.livekit = {
    serviceConfig = systemdHardening.override lib {
      DynamicUser = false;
      User = "livekit";
      Group = "livekit";
      InaccessiblePaths = systemdHardening.service.InaccessiblePaths ++ [
        "-/run/secrets"
        "-/run/secrets.d"
        "-/var/lib/acme"
        "-/var/lib/eturnal"
        "-/run/eturnal"
      ];
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK"
      ];
      LoadCredential = lib.mkAfter [
        "turn-secret:${config.sops.secrets.turn_external_secret.path}"
      ];
    };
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
