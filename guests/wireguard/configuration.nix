{
  config,
  lib,
  pkgs,
  ...
}:

let
  topology = import ../../modules/topology.nix;
  nonPublicIPv4 = import ../../modules/guest/non-public-ipv4.nix;
  nonPublicIPv6 = builtins.fromJSON (builtins.readFile ../../non-public-ipv6.json);
  systemdHardening = (import ../../modules/systemd-hardening.nix).service;

  # Use a separate ULA subnet from incusbr0; only the SNAT address leaves eth0.
  tunnelIPv6Prefix = "fdc6:4b94:d364:2::";
  tunnelIPv6 = id: "${tunnelIPv6Prefix}${toString id}";
  peer = id: publicKey: {
    inherit publicKey;
    presharedKeyFile = "/var/lib/wireguard/peer-10.0.0.${toString id}.psk";
    allowedIPs = [
      "10.0.0.${toString id}/32"
      "${tunnelIPv6 id}/128"
    ];
  };
in
{
  infra.guest.secrets.enable = false;

  boot.kernel.sysctl = {
    "net.ipv4.ip_forward" = 1;
    "net.ipv4.conf.all.rp_filter" = 1;
    "net.ipv4.conf.default.rp_filter" = 1;
    "net.ipv4.conf.all.accept_redirects" = 0;
    "net.ipv4.conf.default.accept_redirects" = 0;
    "net.ipv4.conf.all.send_redirects" = 0;
    "net.ipv4.conf.default.send_redirects" = 0;
    "net.ipv4.conf.all.accept_source_route" = 0;
    "net.ipv4.conf.default.accept_source_route" = 0;
    "net.ipv4.conf.all.secure_redirects" = 0;
    "net.ipv4.conf.default.secure_redirects" = 0;
    "net.ipv4.icmp_echo_ignore_broadcasts" = 1;
    "net.ipv4.icmp_ignore_bogus_error_responses" = 1;
    "net.ipv6.conf.all.forwarding" = 1;
    # Keep learning the upstream default route from Incus RAs while forwarding.
    "net.ipv6.conf.eth0.accept_ra" = 2;
  };

  networking.nftables = {
    enable = true;
    tables.wireguard-exit = {
      family = "inet";
      content = ''
        set non_public_ipv4 {
          type ipv4_addr; flags interval;
          elements = { ${lib.concatStringsSep ", " nonPublicIPv4} }
        }
        set non_public_ipv6 {
          type ipv6_addr; flags interval;
          elements = { ${lib.concatStringsSep ", " nonPublicIPv6} }
        }

        chain input {
          type filter hook input priority filter; policy drop;
          iifname "lo" accept
          # Peers use this guest only as an Internet exit, not as a LAN host
          # or DNS resolver. The encrypted WireGuard UDP listener is on eth0.
          iifname "wg0" counter drop
          ct state { established, related } accept
          iifname "eth0" ip saddr ${topology.gateway_ipv4} udp sport 67 udp dport 68 accept
          iifname "eth0" ip6 saddr fe80::/10 udp sport 547 udp dport 546 accept
          iifname "eth0" meta l4proto ipv6-icmp icmpv6 type { nd-router-advert, nd-neighbor-solicit, nd-neighbor-advert, packet-too-big, mld-listener-query } accept
          iifname "eth0" udp dport 443 accept
          counter drop
        }

        chain forward {
          type filter hook forward priority filter; policy drop;
          # Allow only DNS on the aracha-ovh bridge gateway before blocking private IPs.
          iifname "wg0" oifname "eth0" ip daddr ${topology.gateway_ipv4} meta l4proto { tcp, udp } th dport 53 ct state { new, established } counter accept
          iifname "wg0" ip daddr @non_public_ipv4 counter drop
          iifname "wg0" oifname "eth0" meta nfproto ipv4 ct state { new, established, related } counter accept
          iifname "wg0" ip6 daddr @non_public_ipv6 counter drop
          iifname "wg0" oifname "eth0" ip6 daddr 2000::/3 ct state { new, established, related } counter accept
          iifname "eth0" oifname "wg0" ct state { established, related } ct direction reply counter accept
          counter drop
        }

        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          iifname "wg0" oifname "eth0" meta nfproto ipv4 masquerade fully-random
          iifname "wg0" oifname "eth0" ip6 saddr ${tunnelIPv6Prefix}/64 masquerade fully-random
        }
      '';
    };
  };

  systemd.services.wg-quick-wg0 = {
    bindsTo = [ "nftables.service" ];
    after = [ "nftables.service" ];
    serviceConfig = systemdHardening // {
      CapabilityBoundingSet = [
        "CAP_NET_ADMIN"
        "CAP_NET_BIND_SERVICE"
      ];
      DevicePolicy = "closed";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_NETLINK"
        "AF_UNIX"
      ];
      StateDirectory = "wireguard";
    };
    preStart = lib.mkBefore (
      lib.concatMapStrings (
        peer:
        lib.optionalString (peer.presharedKeyFile != null) ''
          psk=${lib.escapeShellArg peer.presharedKeyFile}
          if [ ! -s "$psk" ]; then
            ${pkgs.coreutils}/bin/install -d -m 0700 ${lib.escapeShellArg (builtins.dirOf peer.presharedKeyFile)}
            tmp=$(umask 077 && ${pkgs.coreutils}/bin/mktemp "$psk.XXXXXX")
            if ! ${pkgs.wireguard-tools}/bin/wg genpsk > "$tmp"; then
              ${pkgs.coreutils}/bin/rm -f "$tmp"
              exit 1
            fi
            ${pkgs.coreutils}/bin/mv -f "$tmp" "$psk"
          fi
        ''
      ) config.networking.wg-quick.interfaces.wg0.peers
    );
  };

  networking.wg-quick.interfaces.wg0 = {
    mtu = 1420;
    listenPort = 443;
    address = [ "${tunnelIPv6 1}/64" ];
    privateKeyFile = "/var/lib/wireguard/private.key";
    generatePrivateKeyFile = true;

    peers = [
      (peer 2 "yU1hCHc9LefpC8GkKX6+sRoHJactW8yBSxxmLEu3WAE=")
      (peer 3 "NGoLYVAykvi/pJifIWEWKBOZXqQpIwX4CSSHUMPSMmU=")
      (peer 4 "gRFWmhi4Pc25xa+fEeoaK9eD81bZLql9HwpezFLIADg=")
    ];
  };
}
