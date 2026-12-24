{ lib, ... }:

let
  systemdHardening = (import ./systemd-hardening.nix).service;
  nixDaemonCacheDir = "nix-daemon";
in
{
  # dbus-broker-launch cannot run as messagebus because it drops privileges for
  # dbus-broker, emits audit records, and activates systemd units.
  systemd.services.dbus-broker.serviceConfig = systemdHardening // {
    # dbus-broker drops to messagebus and inspects /proc/<pid> of peer clients.
    ProcSubset = "all";
    ProtectProc = "default";
    CapabilityBoundingSet = [
      "CAP_AUDIT_WRITE"
      "CAP_SETGID"
      "CAP_SETUID"
    ];
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_NETLINK"
    ];
    # dbus-broker uses memfd_create for broker policy/message buffers.
    SystemCallFilter = systemdHardening.SystemCallFilter ++ [
      "@setuid"
      "capset"
      "memfd_create"
    ];
  };

  systemd.services.nscd.serviceConfig = systemdHardening // {
    ProtectHome = lib.mkForce true;
    # glibc getaddrinfo queries interface addresses over NETLINK_ROUTE.
    RestrictAddressFamilies = systemdHardening.RestrictAddressFamilies ++ [ "AF_NETLINK" ];
    # Keep /run/nscd/socket accessible to non-root clients.
    UMask = "0022";
  };

  # Hosts and guests set max-jobs = 0 (substituter fetches only, no local builds),
  # so nix-daemon only needs a private mount namespace (CAP_SYS_ADMIN + mount)
  # to remount the host's read-only /nix/store writable inside workers.
  systemd.services.nix-daemon = {
    # Keep narinfo/binary-cache SQLite out of /root/.cache (read-only under ProtectHome).
    environment.XDG_CACHE_HOME = "/var/cache/${nixDaemonCacheDir}";
    serviceConfig = systemdHardening // {
      CacheDirectory = nixDaemonCacheDir;
      CapabilityBoundingSet = [
        "CAP_CHOWN"
        "CAP_DAC_OVERRIDE"
        "CAP_DAC_READ_SEARCH"
        "CAP_FOWNER"
        "CAP_SYS_ADMIN"
        "CAP_SYS_PTRACE"
      ];
      # Follow GC root symlinks under /root and /home (e.g. flake-registry.json).
      ProtectHome = "read-only";
      # GC's findRuntimeRoots() scans /proc/<pid> of all running processes.
      ProcSubset = "all";
      ProtectProc = "default";
      ReadWritePaths = [ "/nix" ];
      RestrictAddressFamilies = systemdHardening.RestrictAddressFamilies ++ [ "AF_NETLINK" ];
      RestrictNamespaces = [ "mnt" ];
      SystemCallFilter = systemdHardening.SystemCallFilter ++ [
        "@chown"
        "mount"
      ];
      # Keep newly created store paths and daemon state readable by non-root clients.
      UMask = "0022";
    };
  };

  # Delegate store GC and /proc root scanning to nix-daemon so nix-gc only needs
  # to prune profile generations and talk to the daemon socket.
  systemd.services.nix-gc = {
    after = [ "nix-daemon.socket" ];
    requires = [ "nix-daemon.socket" ];
    environment.NIX_REMOTE = "daemon";
    serviceConfig = systemdHardening // {
      CapabilityBoundingSet = [
        "CAP_DAC_OVERRIDE"
        "CAP_DAC_READ_SEARCH"
        "CAP_FOWNER"
      ];
      PrivateNetwork = true;
      ReadWritePaths = [ "/nix/var/nix/profiles" ];
      RestrictAddressFamilies = [ "AF_UNIX" ];
      # Keep profile symlinks readable by non-root nix clients.
      UMask = "0022";
    };
  };
}
