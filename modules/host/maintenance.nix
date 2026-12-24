{ lib, pkgs, ... }:

let
  maintenanceSchedule = import ../maintenance-schedule.nix;
  systemdHardening = (import ../systemd-hardening.nix).service;
  btrfsBalance = pkgs.writeShellApplication {
    name = "btrfs-balance";
    runtimeInputs = with pkgs; [
      btrfs-progs
      pkgs.infra.btrfs-root-usage
    ];
    text = ''
      usage=$(btrfs-root-usage)
      read -r unallocated device_size _ _ <<<"$usage"

      min_unallocated=$((4 * 1024 * 1024 * 1024))
      if ((unallocated >= min_unallocated && unallocated * 10 >= device_size)); then
        exit 0
      fi

      btrfs balance start -dusage=50 -dlimit=5 /var/lib/btrfs-balance
    '';
  };
in
{
  environment.systemPackages = [ pkgs.infra.nix-store-dedup ];

  systemd.services.nix-store-dedup = {
    description = "Deduplicate identical Nix store files across host and Incus guests";
    serviceConfig = systemdHardening // {
      Type = "oneshot";
      # RestrictSUIDSGID=true installs a seccomp filter that rejects openat2()
      # with ENOSYS because struct open_how cannot be inspected by seccomp.
      # nix-store-dedup never creates or chmods files and relies on openat2()
      # RESOLVE_* flags to confine traversal within untrusted guest stores.
      RestrictSUIDSGID = false;
      # CAP_SYS_ADMIN permits FIDEDUPERANGE on read-only file descriptors;
      # CAP_DAC_READ_SEARCH allows read-only traversal into idmapped guest
      # directories. Only destination mounts need write access, so the host
      # /nix/store remains read-only under ProtectSystem=strict.
      CapabilityBoundingSet = [
        "CAP_SYS_ADMIN"
        "CAP_DAC_READ_SEARCH"
      ];
      PrivateNetwork = true;
      RestrictAddressFamilies = "none";
      ReadWritePaths = [ "-/var/lib/incus-storage" ];
      Nice = 19;
      IOSchedulingClass = "idle";
      ExecStart = lib.getExe pkgs.infra.nix-store-dedup;
    };
  };
  systemd.timers.nix-store-dedup = {
    description = "Daily cross-container Nix store deduplication";
    wantedBy = [ "timers.target" ];
    timerConfig = maintenanceSchedule.mkTimerConfig maintenanceSchedule.daily.nixStoreDedup;
  };

  systemd.services.btrfs-balance = {
    description = "Reclaim partially used Btrfs data chunks on /";
    after = [ "nix-store-dedup.service" ];
    serviceConfig = systemdHardening // {
      Type = "oneshot";
      # Keep ProtectSystem=strict by targeting a writable directory on the same
      # Btrfs filesystem; BTRFS_IOC_BALANCE_V2 still balances the whole filesystem.
      StateDirectory = "btrfs-balance";
      StateDirectoryMode = "0700";
      CapabilityBoundingSet = [ "CAP_SYS_ADMIN" ];
      PrivateNetwork = true;
      RestrictAddressFamilies = "none";
      Nice = 19;
      IOSchedulingClass = "idle";
      ExecStart = lib.getExe btrfsBalance;
    };
  };
  systemd.timers.btrfs-balance = {
    description = "Daily lightweight Btrfs data chunk balance";
    wantedBy = [ "timers.target" ];
    timerConfig = maintenanceSchedule.mkTimerConfig maintenanceSchedule.daily.btrfsBalance;
  };

  # Use in-memory compressed zram swap instead of dm-crypt disk swap.
  zramSwap.enable = true;
}
