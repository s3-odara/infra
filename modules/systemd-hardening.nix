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
    InaccessiblePaths = [
      "-/etc/nixos-secrets"
      "-/var/lib/sops-nix"
    ];
    NoNewPrivileges = true;
    PrivateDevices = true;
    PrivateIPC = true;
    PrivateTmp = true;
    ProtectControlGroups = "private";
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
    StateDirectoryMode = "0700";
    # Re-allow pipe/pipe2 after ~@ipc so shell pipelines and runtimes keep working
    # while POSIX mqueues, memfd_create, and process_madvise stay blocked.
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
      "~@aio"
      "~@keyring"
      "~@ipc"
      "pipe"
      "pipe2"
    ];
    UMask = "0077";
  };

  base = service // {
    TimeoutStartSec = "1m";
  };
in
{
  inherit process service base;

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
    DynamicUser = true;
    MemoryMax = "64M";
    TasksMax = 32;
    TimeoutStartSec = "90s";
  };
}
