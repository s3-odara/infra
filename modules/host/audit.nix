{
  config,
  lib,
  ...
}:

let
  hasSecrets = config.infra.host.secrets.enable;
  systemdHardening = (import ../systemd-hardening.nix).service;
  # Hosts lock root and restrict SSH to `me`, so any session with a login UID
  # set (auid != unset) represents a logged-in user rather than a daemon.
  loggedIn = "-F auid!=unset";
  # Unprivileged Incus containers run under idmapped host UIDs >= 100000.
  incusGuest = "-F uid>=100000";

  rule = filters: key: "-a always,exit -F arch=b64 ${filters} -k ${key}";

  syscall =
    syscalls: extra: key:
    rule (lib.concatStringsSep " " ([ "-S ${syscalls}" ] ++ lib.optional (extra != "") extra)) key;

  watch =
    kind: perms: key: targets:
    map (target: rule "-F ${kind}=${target} -F perm=${perms}" key) (lib.toList targets);

  watchFile = watch "path";
  watchDir = watch "dir";
in
{
  # Linux audit is global to the host kernel (not namespaced), so enabling it on
  # the host records syscalls from both the host and every Incus container.
  security.auditd = {
    enable = true;
    settings = {
      # Avoid CAP_SYS_NICE and setpriority in auditd; systemd applies Nice = -4.
      priority_boost = 0;
      log_format = "ENRICHED";
      # 20 MiB * 60 = 1200 MiB (~16 days uncompressed; ~150-200 MiB on Btrfs zstd).
      max_log_file = 20;
      num_logs = 60;
      max_log_file_action = "ROTATE";
      flush = "INCREMENTAL_ASYNC";
      freq = 50;
      space_left = 75;
      space_left_action = "SYSLOG";
      admin_space_left = 50;
      admin_space_left_action = "SUSPEND";
      disk_full_action = "SUSPEND";
      disk_error_action = "SUSPEND";
    };
  };

  # Avoid duplicating auditd records into journald and evicting system logs.
  systemd.sockets."systemd-journald-audit".enable = false;

  # auditd must stay in the initial network namespace to register with
  # NETLINK_AUDIT, chown /var/log/audit/audit.log for log_group, and read peer
  # /proc/<pid> entries for log_format = "ENRICHED".
  systemd.services.auditd.serviceConfig = systemdHardening // {
    CapabilityBoundingSet = [
      "CAP_AUDIT_CONTROL"
      "CAP_AUDIT_READ"
      "CAP_AUDIT_WRITE"
    ];
    Nice = -4;
    ProcSubset = "all";
    ProtectProc = "default";
    # auditd and audit clients share /run/audit; keep the module default mode.
    RuntimeDirectoryMode = lib.mkForce "0755";
    RestrictAddressFamilies = [
      "AF_UNIX"
      "AF_NETLINK"
    ];
    SystemCallFilter = systemdHardening.SystemCallFilter ++ [ "@chown" ];
  };

  # Ensure /boot and /run/wrappers/bin/doas exist before loading path watches.
  systemd.services.audit-rules-nixos.after = [
    "local-fs.target"
    "suid-sgid-wrappers.service"
  ];

  security.audit = {
    # Lock audit rules (-e 2) after boot so even root cannot disable or flush
    # them without rebooting.
    enable = "lock";
    backlogLimit = 8192;
    failureMode = "printk";

    # Host kernels disable IA32_EMULATION and X86_X32_ABI, so b64 rules suffice.
    rules = lib.flatten [
      # Drop high-volume non-security PAM/crypto noise first.
      "-a never,exclude -F msgtype=CRYPTO_KEY_USER"
      "-a never,exclude -F msgtype=CRED_REFR"

      # Attack detection: fileless execution (in-memory binaries).
      (syscall "memfd_create" "" "fileless_exec")
      (syscall "execveat" "" "fileless_exec")

      # Attack detection: process injection and blocked kernel attack surfaces.
      (syscall "ptrace" "" "proc_inject")
      (syscall "bpf,kexec_load,kexec_file_load,userfaultfd,process_vm_readv,process_vm_writev" ""
        "kernel_exploit_attempt"
      )

      # Attack detection: container escape and mount/namespace manipulation.
      (syscall "mount,umount2,pivot_root,chroot" "" "container_escape")
      (syscall "unshare,setns" loggedIn "namespace_change")
      (syscall "unshare,setns" incusGuest "namespace_change")

      # Privilege escalation (hosts use doas with sudo disabled).
      (watchFile "x" "doas_exec" "/run/wrappers/bin/doas")
      (watchFile "wa" "doas_config" "/etc/doas.conf")
      (syscall "setuid,setgid,setreuid,setregid,setresuid,setresgid" loggedIn "priv_esc")
      (syscall "chmod,fchmod,fchmodat,chown,fchown,fchownat,lchown" loggedIn "perm_mod")

      # Post-compromise reconnaissance and lateral movement: record all execve
      # across the host and every Incus container with arguments.
      (syscall "execve" "" "exec")

      # Defense evasion: clock tampering (settimeofday/clock_settime globally;
      # adjtimex only for logged-in sessions to avoid chronyd adjustments) and
      # file deletion from logged-in sessions.
      (syscall "settimeofday,clock_settime" "" "time_change")
      (syscall "adjtimex" loggedIn "time_change")
      (syscall "unlink,unlinkat,rename,renameat,renameat2" loggedIn "delete")

      # Lateral movement: packet sniffing sockets (AF_PACKET = 17) and hostname changes.
      (syscall "socket" "-F a0=17" "packet_sniff")
      (syscall "sethostname,setdomainname" "" "hostname_change")

      # Reconnaissance: permission-denied file probing by logged-in sessions
      # and unprivileged Incus container processes.
      (map
        (
          { exit, subject }:
          syscall "openat,openat2,creat,truncate,ftruncate" "-F exit=${exit} ${subject}" "access_denied"
        )
        (
          lib.cartesianProduct {
            exit = [
              "-EACCES"
              "-EPERM"
            ];
            subject = [
              loggedIn
              incusGuest
            ];
          }
        )
      )

      # Host credential, secret, network, sysctl, and persistence targets.
      (watchDir "rwa" "secrets_access" "/etc/nixos-secrets")
      (lib.optional hasSecrets (watchFile "rwa" "secrets_access" "/var/lib/sops-nix/key.txt"))
      (watchDir "wa" "ssh_config" "/etc/ssh")
      (watchFile "wa" "identity" [
        "/etc/passwd"
        "/etc/shadow"
        "/etc/group"
        "/etc/gshadow"
      ])
      (watchDir "wa" "pam_config" "/etc/pam.d")
      (watchFile "wa" "network_config" "/etc/hosts")
      (watchDir "wa" "network_config" "/etc/systemd/network")
      (watchDir "wa" "sysctl_mod" "/etc/sysctl.d")
      (watchDir "wa" "persistence" [
        "/etc/systemd/system"
        "/boot"
      ])
      (watchDir "wa" "audit_tamper" "/etc/audit")
    ];
  };
}
