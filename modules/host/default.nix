{
  config,
  configurationName,
  lib,
  pkgs,
  ...
}:

let
  incusBridge = "incusbr0";
  maintenanceSchedule = import ../maintenance-schedule.nix;
  systemdHardening = import ../systemd-hardening.nix;
in
{
  imports = [
    ../common.nix
    ./apparmor.nix
    ./audit.nix
    ./ct-monitor.nix
    ./disko.nix
    ./hardening.nix
    ./journal.nix
    ./kernel.nix
    ./maintenance.nix
    ./monitoring.nix
    ./secrets.nix
    ./unbound.nix
    ./uplink.nix
    ./wg-admin.nix
  ];

  networking = {
    hostName = configurationName;
    useNetworkd = true;
    useDHCP = false;
    enableIPv6 = true;
    nftables = {
      enable = true;
      flushRuleset = false;
      # Current workloads do not require IPv4 options. Drop them on all interfaces
      # at the host's prerouting hook before conntrack, including forwarded traffic.
      tables."ipv4-options-guard" = {
        family = "inet";
        content = ''
          chain pre {
            type filter hook prerouting priority -310; policy accept;
            ip hdrlength gt 5 counter drop
          }
        '';
      };
      # Bridged DHCPv6 multicast can reach the host input chain as ct invalid.
      # Priority -300 runs before bridge conntrack at -200.
      tables."incus-dhcpv6-notrack" = {
        family = "bridge";
        content = ''
          chain pre {
            type filter hook prerouting priority -300; policy accept;
            meta ibrname "${incusBridge}" ip6 saddr fe80::/10 ip6 daddr ff02::1:2 udp sport 546 udp dport 547 counter notrack
          }
        '';
      };
    };
    # Default-drop forwarding. The built-in chain also accepts DNAT port
    # forwards and ICMPv6; allow guest intra-bridge and outbound traffic.
    firewall.filterForward = true;
    firewall.extraForwardRules = ''
      iifname "${incusBridge}" oifname { "${incusBridge}", "uplink0" } accept
    '';
    # Allow guests to reach the DHCP/DNS service on the managed Incus bridge.
    firewall.interfaces.${incusBridge} = {
      allowedTCPPorts = [ 53 ];
      allowedUDPPorts = [
        53
        67
        547
      ];
    };
    # Keep host administration on IPv4; only forwarded services gain IPv6.
    firewall.extraInputRules = ''
      iifname "uplink0" meta nfproto ipv4 tcp dport 22 accept
    '';
  };

  # Required storage, network, and WireGuard drivers are built into the kernel.
  boot.initrd.includeDefaultModules = false;
  # Incus requests this for VM support, which container-only hosts omit.
  boot.kernelModules.vhost_vsock = lib.mkForce false;
  # Omit classic dbus-daemon (libdbus) from stage 1; systemctl falls back to its private socket.
  boot.initrd.systemd.dbus.enable = false;
  boot.initrd.systemd.tpm2.enable = false;
  systemd.tpm2.enable = false;
  # All mounts are declared explicitly via disko/fstab; disable implicit GPT
  # partition auto-discovery (e.g. stale swap partitions).
  boot.kernelParams = [ "systemd.gpt_auto=0" ];
  # The host kernels use CONFIG_MODULES=n.
  boot.modprobeConfig.enable = false;

  # BBR congestion control with the fq qdisc (both built into the kernel),
  # and Explicit Congestion Notification negotiated on every connection.
  boot.kernel.sysctl = {
    "net.ipv4.tcp_congestion_control" = "bbr";
    "net.core.default_qdisc" = "fq";
    # value 1 = enable classic ECN both incoming/outgoing
    "net.ipv4.tcp_ecn" = 1;
    "net.ipv4.tcp_ecn_fallback" = 1;
    # Favor compressing anonymous pages into in-memory zram over evicting file
    # cache, and disable swap readahead since zram has no seek penalty.
    "vm.swappiness" = 180;
    "vm.page-cluster" = 0;
  };

  # CONFIG_MODULES=n leaves an empty /lib/modules directory in buildEnv. Avoid
  # passing that directory's `.` entry to depmod in aggregateModules.
  nixpkgs.overlays = [
    (final: prev: {
      aggregateModules =
        modules:
        (prev.aggregateModules modules).overrideAttrs (old: {
          postBuild = ''
            shopt -s nullglob
            modulePaths=("$out/lib/modules/"*)
            shopt -u nullglob
            if [ "''${#modulePaths[@]}" -eq 0 ]; then
              echo "No modules found."
              exit 0
            fi
          ''
          + old.postBuild;
        });
    })
  ];

  # Privileged administration uses `me` with doas (not wheel) and locked root.
  users.users.root.hashedPassword = "!";
  users.users.me = {
    isNormalUser = true;
    uid = 1000;
    extraGroups = [ "incus" ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICblPjqCTllD9zDPGS++Urlw4XqyXixufgn8iFEoDnkK"
    ];
    # nixos-anywhere --extra-files ./bootstrap
    hashedPasswordFile = "/etc/nixos-secrets/me-password-hash";
  };

  security.sudo.enable = false;
  security.doas = {
    enable = true;
    extraRules = [
      {
        users = [ "me" ];
        persist = true;
      }
    ];
  };

  virtualisation.incus = {
    enable = true;
    # Prefer the current stable release over the NixOS module's LTS default.
    package = pkgs.incus;
  };

  # Incus guests do not need lxcfs; keep the userspace daemon and its FUSE
  # kernel dependency (CONFIG_FUSE_FS=n) out of the host.
  virtualisation.lxc.lxcfs.enable = lib.mkForce false;
  # NixOS's incus module unconditionally requires lxcfs.service; leave `after`
  # untouched since ordering against a missing unit is harmless.
  systemd.services.incus.requires = lib.mkForce [ "incus.socket" ];

  services.chrony = {
    enable = true;
    enableMemoryLocking = false;
    enableRTCTrimming = false;
    servers = [ "time.cloudflare.com" ];
    enableNTS = true;

    makestep = {
      enable = true;
      threshold = 1.0;
      limit = 3;
    };

    extraConfig = ''
      # Operate only as an authenticated NTS client.
      port 0
      cmdport 0
      authselectmode require

      maxupdateskew 100
      maxdrift 50
      maxchange 10 0 5
      logchange 0.5
    '';
  };

  # Client-only NTS mode (port 0, cmdport 0, enableRTCTrimming = false,
  # enableMemoryLocking = false) needs neither CAP_NET_BIND_SERVICE,
  # CAP_SYS_RESOURCE, nor RTC/PPS/PTP device access.
  # chronyc creates a reply socket under /run/chrony. Let the capability-free
  # health monitor use it through membership in the chrony group.
  systemd.services.chronyd.serviceConfig =
    systemdHardening.override lib {
      CapabilityBoundingSet = [
        "CAP_CHOWN"
        "CAP_DAC_OVERRIDE"
        "CAP_SETGID"
        "CAP_SETUID"
        "CAP_SYS_TIME"
      ];
      DeviceAllow = [ ];
      ProtectClock = false;
      SystemCallFilter = systemdHardening.service.SystemCallFilter ++ [
        "@clock"
        "@setuid"
        "capset"
        "@chown"
      ];
      UMask = "0007";
    }
    // {
      ReadWritePaths = [ "/run/chrony" ];
    };
  systemd.tmpfiles.rules = [ "d /run/chrony 0770 chrony chrony - -" ];

  services.openssh = {
    enable = true;
    openFirewall = false;
    authorizedKeysInHomedir = false;
    listenAddresses = [
      {
        addr = "0.0.0.0";
        port = 22;
      }
    ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      LoginGraceTime = 60;
      MaxStartups = "10:30:60";
      PerSourceMaxStartups = 3;
      PerSourcePenalties = "min:30s authfail:10s invaliduser:10s grace-exceeded:30s max:10m";
      AllowUsers = [ "me" ];
      DisableForwarding = true;
      PermitUserEnvironment = false;
      LogLevel = "VERBOSE";
    };
  };

  system.autoUpgrade = {
    operation = "boot";
    allowReboot = false;
    dates = maintenanceSchedule.daily.hostUpgrade.calendar;
    randomizedDelaySec = maintenanceSchedule.daily.hostUpgrade.delay;
  };

  # Reboot on any host generation change (not just kernel/initrd/modules) so
  # Incus/LXC, locked audit rules, and guest containers all restart cleanly.
  systemd.services.nixos-upgrade.postStart = ''
    set -euo pipefail
    booted="$(${pkgs.coreutils}/bin/readlink -f /run/booted-system)"
    built="$(${pkgs.coreutils}/bin/readlink -f /nix/var/nix/profiles/system)"

    if [ "$booted" != "$built" ]; then
      ${config.systemd.package}/bin/shutdown -r +1
    fi
  '';

  systemd.timers.logrotate.timerConfig = {
    Persistent = false;
    RandomizedDelaySec = "1h";
    FixedRandomDelay = true;
    AccuracySec = "1s";
  };

  environment.systemPackages = with pkgs; [
    git
    just
    opentofu
  ];
}
