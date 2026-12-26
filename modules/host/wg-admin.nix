{
  config,
  lib,
  ...
}:

let
  topology = import ../topology.nix;
  listenPort = 51820;
  hostAddress = "10.77.4.1";
  peerAddress = "10.77.4.2";
  guestUdpPortConflict = lib.any (
    guest:
    lib.any (port: port.protocol == "udp" && lib.toInt port.port == listenPort) (
      guest.public_ports or [ ]
    )
    || lib.any (range: listenPort >= range.start && listenPort <= range.end) (
      builtins.attrValues (guest.public_udp_port_ranges or { })
    )
  ) (builtins.attrValues topology.guests);
in
{
  config = {
    assertions = [
      {
        assertion = !guestUdpPortConflict;
        message = "wg-admin UDP port ${toString listenPort} conflicts with a guest public UDP forward in topology.json.";
      }
    ];

    sops.secrets.wg_admin_private_key = {
      owner = "systemd-network";
      restartUnits = [ "systemd-networkd.service" ];
    };

    # A missing key only breaks wg-admin; networkd and uplink0 still start.
    systemd.services.systemd-networkd = {
      wants = [ "sops-install-secrets.service" ];
      after = [ "sops-install-secrets.service" ];
    };

    systemd.network.netdevs."20-wg-admin" = {
      netdevConfig = {
        Kind = "wireguard";
        Name = "wg-admin";
        # Stay below 1420 to avoid PMTUD black holes over IPv6 / MAP-E / DS-Lite uplinks.
        MTUBytes = 1380;
      };
      wireguardConfig = {
        ListenPort = listenPort;
        PrivateKeyFile = config.sops.secrets.wg_admin_private_key.path;
      };
      wireguardPeers = [
        {
          PublicKey = "2YKRWcXQLm3HENgGmR1V9+W/42vxBEF0W/H5f3zYuWo=";
          AllowedIPs = [ "${peerAddress}/32" ];
        }
      ];
    };

    systemd.network.networks."20-wg-admin" = {
      matchConfig.Name = "wg-admin";
      address = [ "${hostAddress}/29" ];
      linkConfig.RequiredForOnline = "no";
      networkConfig = {
        LinkLocalAddressing = "no";
      };
    };

    # AllowedIPs already restricts the tunnel source to peerAddress.
    networking.firewall.interfaces = {
      uplink0.allowedUDPPorts = [ listenPort ];
      wg-admin.allowedTCPPorts = [ 22 ];
    };
  };
}
