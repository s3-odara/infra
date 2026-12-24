let
  # Restrictions that do not create a private mount namespace.
  process = {
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictRealtime = true;
    SystemCallArchitectures = "native";
  };

  service = process // {
    CacheDirectoryMode = "0700";
    CapabilityBoundingSet = "";
    DevicePolicy = "closed";
    InaccessiblePaths = [
      "-/etc/nixos-secrets"
      "-/var/lib/sops-nix"
    ];
    LogsDirectoryMode = "0700";
    NoNewPrivileges = true;
    PrivateDevices = true;
    PrivateIPC = true;
    PrivateTmp = true;
    ProcSubset = "pid";
    ProtectControlGroups = "strict";
    ProtectHome = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectProc = "invisible";
    ProtectSystem = "strict";
    RemoveIPC = true;
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_INET"
      "AF_INET6"
    ];
    RestrictNamespaces = true;
    RestrictSUIDSGID = true;
    RuntimeDirectoryMode = "0700";
    StateDirectoryMode = "0700";
    # Keep SIGSYS default (overriding upstream EPERM) so kernel SECCOMP audit records fire.
    SystemCallErrorNumber = "";
    # Re-allow pipe/pipe2 after ~@ipc so shell pipelines and runtimes keep working
    # while POSIX mqueues, memfd_create, and process_madvise stay blocked.
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
      "~@aio"
      "~@keyring"
      "~@ipc"
      "~@resources"
      "~@setuid"
      "pipe"
      "pipe2"
    ];
    UMask = "0077";
  };

  base = service // {
    TimeoutStartSec = "1m";
  };

  # Override upstream NixOS module defaults (priority 100) while preserving
  # explicit module merge helpers (mkForce, mkAfter, mkBefore, mkDefault).
  override =
    lib: extra:
    lib.mapAttrs (
      _: value: if lib.isAttrs value && value ? _type then value else lib.mkOverride 90 value
    ) (service // extra);
in
{
  inherit
    process
    service
    base
    override
    ;

  backup = base // {
    # Read service-owned state and connect to Knot's control socket without
    # retaining mount, ptrace, network-administration, or other capabilities.
    CapabilityBoundingSet = [
      "CAP_DAC_READ_SEARCH"
      "CAP_DAC_OVERRIDE"
    ];
    TimeoutStartSec = "10m";
  };

  notification = base // {
    Type = "oneshot";
    DynamicUser = true;
    PrivateUsers = true;
    MemoryMax = "64M";
    TasksMax = 32;
    TimeoutStartSec = "90s";
  };
}
