{
  config,
  guestName,
  lib,
  ...
}:

let
  cfg = config.infra.guest.egressPolicy;
  topology = import ../topology.nix;
  nonPublicIPv4 = import ./non-public-ipv4.nix;
  nonPublicIPv6 = builtins.fromJSON (builtins.readFile ../../non-public-ipv6.json);
  publicModes = [
    "public-ipv4"
    "public-ip"
    "public-https"
  ];
  enabled = cfg.users != { };
  userEntries = lib.attrsToList cfg.users;
  needsNonPublicSet = lib.any (entry: builtins.elem entry.value.mode publicModes) userEntries;
  needsIPv6Set = lib.any (entry: entry.value.mode == "public-ip") userEntries;

  chainName = name: "${lib.replaceStrings [ "-" ] [ "_" ] name}_egress";

  renderChain =
    { name, value }:
    let
      isPublic = builtins.elem value.mode publicModes;
      rules =
        lib.optional (value.mode != "custom") "ct direction reply counter accept"
        ++ value.extraRules
        ++ lib.optionals value.allowGatewayDns [
          "ip daddr ${topology.gateway_ipv4} udp dport 53 counter accept"
          "ip daddr ${topology.gateway_ipv4} tcp dport 53 counter accept"
        ]
        ++ lib.optional isPublic "ip daddr @non_public_ipv4 counter reject with icmpx type admin-prohibited"
        ++ lib.optional (builtins.elem value.mode [
          "public-ipv4"
          "public-ip"
        ]) "meta nfproto ipv4 counter accept"
        ++ lib.optionals (value.mode == "public-ip") [
          "ip6 daddr @non_public_ipv6 counter reject with icmpx type admin-prohibited"
          "ip6 daddr 2000::/3 counter accept"
        ]
        ++ lib.optional (value.mode == "public-https") "meta nfproto ipv4 tcp dport 443 counter accept"
        ++ [ "counter reject with icmpx type admin-prohibited" ];
    in
    ''
      chain ${chainName name} {
        ${lib.concatStringsSep "\n    " rules}
      }
    '';

  allServices = lib.unique (lib.concatMap (entry: entry.value.services) userEntries);
  allUsers = lib.unique (map (entry: entry.value.user) userEntries);
in
{
  options.infra.guest.egressPolicy = {
    users = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, name, ... }:
          {
            options = {
              user = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "System user name matched by meta skuid.";
              };

              services = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Systemd service names bound to nftables.service.";
              };

              mode = lib.mkOption {
                type = lib.types.enum [
                  "reply-only"
                  "public-ipv4"
                  "public-ip"
                  "public-https"
                  "custom"
                ];
                description = "Base egress policy applied after extraRules.";
              };

              allowGatewayDns = lib.mkOption {
                type = lib.types.bool;
                default = builtins.elem config.mode publicModes;
                description = "Allow UDP/TCP port 53 to topology.gateway_ipv4.";
              };

              extraRules = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Additional nftables rules evaluated before the mode's base policy.";
              };
            };
          }
        )
      );
      default = { };
      description = "Per-UID nftables egress rules.";
    };
  };

  config = lib.mkIf enabled {
    networking.nftables = {
      enable = true;
      tables."${guestName}-egress" = {
        family = "inet";
        content =
          lib.optionalString needsNonPublicSet ''
            set non_public_ipv4 {
              type ipv4_addr; flags interval;
              elements = { ${lib.concatStringsSep ", " nonPublicIPv4} }
            }

          ''
          + lib.optionalString needsIPv6Set ''
            set non_public_ipv6 {
              type ipv6_addr; flags interval;
              elements = { ${lib.concatStringsSep ", " nonPublicIPv6} }
            }

          ''
          + ''
            chain output {
              type filter hook output priority filter; policy accept;
              ${lib.concatMapStringsSep "\n  " (
                entry: ''meta skuid "${entry.value.user}" jump ${chainName entry.name}''
              ) userEntries}
            }

            ${lib.concatMapStringsSep "\n" renderChain userEntries}
          '';
      };
      # The build sandbox has no guest service users. Only nft --check's copy is
      # rewritten; the installed rules resolve the existing guest users by name.
      preCheckRuleset = lib.mkAfter ''
        substituteInPlace ruleset.conf \
          ${lib.concatMapStringsSep " \\\n  " (
            user: "--replace-fail 'meta skuid \"${user}\"' 'meta skuid 65534'"
          ) allUsers}
      '';
    };

    systemd.services = lib.genAttrs allServices (_: {
      bindsTo = [ "nftables.service" ];
      after = [ "nftables.service" ];
    });
  };
}
