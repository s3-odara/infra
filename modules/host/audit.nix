{ lib, ... }:

let
  # Hosts lock root and restrict SSH to `me`, so any session with a login UID
  # set (auid != unset) represents a logged-in user rather than a daemon.
  loggedIn = "-F auid!=unset";
  # Unprivileged Incus containers run under idmapped host UIDs >= 100000.
  incusGuest = "-F uid>=100000";

  syscall =
    syscalls: extra: key:
    lib.concatStringsSep " " (
      [ "-a always,exit -F arch=b64 -S ${syscalls}" ]
      ++ lib.optional (extra != "") extra
      ++ [ "-k ${key}" ]
    );

  watchFiles =
    perms: key: paths:
    map (path: "-a always,exit -F arch=b64 -F path=${path} -F perm=${perms} -k ${key}") paths;

  watchDirs =
    perms: key: dirs:
    map (dir: "-a always,exit -F arch=b64 -F dir=${dir} -F perm=${perms} -k ${key}") dirs;
in
{
  # Linux audit is global to the host kernel (not namespaced), so enabling it on
  # the host records syscalls from both the host and every Incus container.
  security.auditd = {
    enable = true;
    settings = {
      log_format = "ENRICHED";
      max_log_file = 20;
      num_logs = 10;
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

  # Ensure /boot and /run/wrappers/bin/doas exist before loading path watches.
  systemd.services.audit-rules-nixos = {
    after = [
      "local-fs.target"
      "suid-sgid-wrappers.service"
    ];
    wants = [ "suid-sgid-wrappers.service" ];
  };

  security.audit = {
    enable = true;
    backlogLimit = 8192;
    failureMode = "printk";

    # Host kernels disable IA32_EMULATION and X86_X32_ABI, so b64 rules suffice.
    rules = [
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
      (syscall "setuid,setgid,setreuid,setregid,setresuid,setresgid" loggedIn "priv_esc")
      (syscall "chmod,fchmod,fchmodat,chown,fchown,fchownat,lchown" loggedIn "perm_mod")
    ]
    ++ watchFiles "x" "priv_esc" [ "/run/wrappers/bin/doas" ]
    ++ watchFiles "wa" "priv_esc" [ "/etc/doas.conf" ]
    ++ [
      # Post-compromise reconnaissance and lateral movement: record all execve
      # across the host and every Incus container with arguments.
      (syscall "execve" "" "exec")

      # Defense evasion: clock tampering and file deletion from logged-in sessions.
      (syscall "adjtimex,settimeofday,clock_settime" loggedIn "time_change")
      (syscall "unlink,unlinkat,rename,renameat,renameat2" loggedIn "delete")

      # Lateral movement: packet sniffing sockets (AF_PACKET = 17) and hostname changes.
      (syscall "socket" "-F a0=17" "packet_sniff")
      (syscall "sethostname,setdomainname" "" "network_mod")
    ]
    # Reconnaissance: permission-denied file probing by logged-in sessions
    # and unprivileged Incus container processes.
    ++
      map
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
    # Host credential, secret, network, sysctl, and persistence targets.
    ++ watchDirs "rwa" "secrets_access" [ "/etc/nixos-secrets" ]
    ++ watchDirs "wa" "ssh_config" [ "/etc/ssh" ]
    ++ watchFiles "wa" "identity" [
      "/etc/passwd"
      "/etc/shadow"
      "/etc/group"
      "/etc/gshadow"
    ]
    ++ watchDirs "wa" "pam_config" [ "/etc/pam.d" ]
    ++ watchFiles "wa" "network_mod" [ "/etc/hosts" ]
    ++ watchDirs "wa" "network_mod" [ "/etc/systemd/network" ]
    ++ watchDirs "wa" "sysctl_mod" [ "/etc/sysctl.d" ]
    ++ watchDirs "wa" "persistence" [
      "/etc/systemd/system"
      "/boot"
    ]
    ++ watchDirs "wa" "audit_tamper" [ "/etc/audit" ];
  };
}
