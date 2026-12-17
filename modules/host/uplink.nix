{
  config,
  configurationName,
  lib,
  ...
}:

let
  cfg = config.infra.host.uplink;
  topology = import ../topology.nix;
  host = topology.hosts.${configurationName};
in
{
  options.infra.host.uplink = {
    macAddress = lib.mkOption {
      type = lib.types.strMatching "([0-9a-f]{2}:){5}[0-9a-f]{2}";
      description = "MAC address of the NIC renamed to uplink0.";
    };
  };

  config = {
    assertions = [
      {
        assertion =
          builtins.isInt host.public_ipv6_prefix_length
          && host.public_ipv6_prefix_length >= 1
          && host.public_ipv6_prefix_length <= 128;
        message = "topology.json hosts.${configurationName}.public_ipv6_prefix_length must be an integer between 1 and 128.";
      }
      {
        assertion =
          builtins.isInt host.public_ipv4_prefix_length
          && host.public_ipv4_prefix_length >= 0
          && host.public_ipv4_prefix_length <= 32;
        message = "topology.json hosts.${configurationName}.public_ipv4_prefix_length must be an integer between 0 and 32.";
      }
    ];

    systemd.network.links."10-uplink" = {
      matchConfig.MACAddress = cfg.macAddress;
      linkConfig.Name = "uplink0";
    };

    systemd.network.networks."10-uplink" = {
      matchConfig.Name = "uplink0";
      address = [
        "${host.public_ipv4}/${toString host.public_ipv4_prefix_length}"
        "${host.public_ipv6}/${toString host.public_ipv6_prefix_length}"
      ];
      routes = [
        {
          Gateway = host.public_ipv4_gateway;
          # Required for /32 uplinks whose gateway lies outside the host prefix;
          # harmless on /23 and /24.
          GatewayOnLink = true;
        }
        {
          Destination = "::/0";
          Gateway = host.public_ipv6_gateway;
          GatewayOnLink = true;
        }
      ];
      networkConfig = {
        LLDP = false;
        IPv6AcceptRA = false;
        LinkLocalAddressing = "ipv6";
      };
    };
  };
}
