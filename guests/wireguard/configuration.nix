{
  config,
  configurationName,
  lib,
  pkgs,
  ...
}:

let
  nonPublicIPv4 = import ../../modules/guest/non-public-ipv4.nix;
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
  };

  networking.hostName = configurationName;
  networking.useDHCP = true;
  networking.firewall.enable = false;

  networking.nftables = {
    enable = true;
    flushRuleset = false;
    tables.wireguard-exit = {
      family = "inet";
      content = ''
        set non_public_ipv4 {
          type ipv4_addr; flags interval;
          elements = { ${lib.concatStringsSep ", " nonPublicIPv4} }
        }

        chain input {
          type filter hook input priority filter; policy drop;
          iifname "lo" accept
          # Peers use this guest only as an Internet exit, not as a LAN host
          # or DNS resolver. The encrypted WireGuard UDP listener is on eth0.
          iifname "wg0" counter drop
          ct state { established, related } accept
          iifname "eth0" ip saddr 10.77.3.1 udp sport 67 udp dport 68 accept
          iifname "eth0" udp dport 443 accept
          counter drop
        }

        chain forward {
          type filter hook forward priority filter; policy drop;
          # Allow only DNS on the aracha-ovh bridge gateway before blocking private IPs.
          iifname "wg0" oifname "eth0" ip daddr 10.77.3.1 meta l4proto { tcp, udp } th dport 53 ct state { new, established } counter accept
          iifname "wg0" ip daddr @non_public_ipv4 counter drop
          iifname "wg0" oifname "eth0" meta nfproto ipv4 ct state { new, established, related } counter accept
          iifname "eth0" oifname "wg0" ct state { established, related } ct direction reply counter accept
          counter drop
        }

        chain postrouting {
          type nat hook postrouting priority srcnat; policy accept;
          iifname "wg0" oifname "eth0" meta nfproto ipv4 masquerade fully-random
        }
      '';
    };
  };

  systemd.services.wg-quick-wg0 = {
    bindsTo = [ "nftables.service" ];
    after = [ "nftables.service" ];
    serviceConfig = {
      CapabilityBoundingSet = [
        "CAP_NET_ADMIN"
        "CAP_NET_BIND_SERVICE"
      ];
      DevicePolicy = "closed";
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateIPC = true;
      PrivateTmp = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      ProtectSystem = "strict";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_NETLINK"
        "AF_UNIX"
      ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      StateDirectory = "wireguard";
      StateDirectoryMode = "0700";
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@mount"
        "~@reboot"
        "~@swap"
        "~@module"
        "~@raw-io"
        "~@obsolete"
        "~@debug"
        "~@cpu-emulation"
      ];
      UMask = "0077";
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
    privateKeyFile = "/var/lib/wireguard/private.key";
    generatePrivateKeyFile = true;

    peers = [
      {
        publicKey = "yU1hCHc9LefpC8GkKX6+sRoHJactW8yBSxxmLEu3WAE=";
        presharedKeyFile = "/var/lib/wireguard/peer-10.0.0.2.psk";
        allowedIPs = [ "10.0.0.2/32" ];
      }
      {
        publicKey = "NGoLYVAykvi/pJifIWEWKBOZXqQpIwX4CSSHUMPSMmU=";
        presharedKeyFile = "/var/lib/wireguard/peer-10.0.0.3.psk";
        allowedIPs = [ "10.0.0.3/32" ];
      }
    ];
  };

  system.stateVersion = "26.05";
}
