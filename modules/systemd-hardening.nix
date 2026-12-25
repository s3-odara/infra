let
  service = {
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    ProtectClock = true;
    ProtectHostname = true;
    RestrictRealtime = true;
    SystemCallArchitectures = "native";
    AmbientCapabilities = "";
    CacheDirectoryMode = "0700";
    CapabilityBoundingSet = "";
    DevicePolicy = "closed";
    InaccessiblePaths = [
      "-/etc/nixos-secrets"
      "-/run/secrets"
      "-/run/secrets.d"
      "-/var/lib/acme"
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
    # while POSIX mqueues, memfd_create, and process_madvise stay blocked. Return
    # EPERM for ~@aio so runtimes probing io_uring/aio fall back instead of SIGSYS.
    SystemCallFilter = [
      "@system-service"
      "~@privileged"
      "~@aio:EPERM"
      "~@keyring"
      "~@ipc"
      "~@memlock"
      "~@resources"
      "~@setuid"
      "pipe"
      "pipe2"
    ];
    UMask = "0077";
  };

  bindPrivilegedPort = {
    AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
    CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
  };

  oneshot = service // {
    Type = "oneshot";
    TimeoutStartSec = "1m";
  };

  # Override upstream NixOS module hardening defaults (priority 100).
  # Pass only hardening exceptions here; merge unit execution settings
  # (LoadCredential, ExecStartPre, StateDirectory, etc.) with `//` so
  # standard NixOS module merging applies to them.
  override = lib: exceptions: lib.mapAttrs (_: lib.mkOverride 90) (service // exceptions);
in
{
  inherit
    service
    bindPrivilegedPort
    oneshot
    override
    ;

  backup = oneshot // {
    # Read service-owned state and connect to Knot's control socket without
    # retaining mount, ptrace, network-administration, or other capabilities.
    CapabilityBoundingSet = [
      "CAP_DAC_READ_SEARCH"
      "CAP_DAC_OVERRIDE"
    ];
    TimeoutStartSec = "10m";
  };

  notification = oneshot // {
    DynamicUser = true;
    PrivateUsers = true;
    MemoryMax = "64M";
    TasksMax = 32;
    TimeoutStartSec = "90s";
  };
}
