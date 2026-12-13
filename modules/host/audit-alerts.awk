BEGIN {
  INCUS_IDMAP_MIN_UID = 100000
  INCUS_IDMAP_BASE = 1000000
  INCUS_IDMAP_SIZE = 65536
  lookback = (lookback == "" ? 60 : lookback + 0)

  split("proc_inject time_change fileless_exec kernel_exploit_attempt packet_sniff container_escape priv_esc namespace_change hostname_change", tmp)
  for (i in tmp) {
    watched[tmp[i]] = 1
  }
  split("secrets_access audit_tamper doas_exec doas_config identity persistence ssh_config pam_config sysctl_mod network_config", ptmp)
  for (i in ptmp) {
    path_watch[ptmp[i]] = 1
    watched[ptmp[i]] = 1
  }
  delete counts
  delete pending
  delete ev_other_subvol
  delete ev_path_rule
  delete ev_path_rule_ok
  delete boot_installer_pid
  delete exec_boot_kind
  delete exec_boot_pid
}

function field(line, name,    m) {
  if (match(line, "(^|[ \035])" name "=\"([^\"]+)\"", m)) {
    return m[2]
  }
  if (match(line, "(^|[ \035])" name "=([^ \t\r\n]+)", m)) {
    return m[2]
  }
  return ""
}

function path_under(p, re) {
  return p ~ re && p !~ /(^|\/)\.\.(\/|$)/
}

function track_all_paths(state, id, matched) {
  if (!matched) {
    state[id] = 0
  } else if (!(id in state)) {
    state[id] = 1
  }
}

function matches_path_rule(rule, p) {
  if (rule == "sops-key") {
    return p == "/var/lib/sops-nix/key.txt"
  }
  if (rule == "systemd-mount-secrets") {
    return p == "/run/systemd/mount-rootfs/etc/nixos-secrets"
  }
  if (rule == "boot-installer") {
    return path_under(p, "^/boot(/|$)")
  }
  return 0
}

function or_q(v) {
  return v != "" ? v : "?"
}

function nix_store_path(p, pat) {
  return p ~ ("^/nix/store/[0-9a-z]{32}-" pat)
}

function is_daemon_auid(au) {
  return au == "4294967295"
}

function is_guest_uid(u) {
  return u ~ /^[0-9]+$/ && u + 0 >= INCUS_IDMAP_MIN_UID
}

function is_guest_root_uid(uid_num) {
  return uid_num >= INCUS_IDMAP_BASE && (uid_num - INCUS_IDMAP_BASE) % INCUS_IDMAP_SIZE == 0
}

function is_expected_avc(op, profile) {
  # Unprivileged Incus container systemd units probe restricted mounts under
  # their container AppArmor profile during startup and oneshot sandboxing.
  return op == "mount" && profile ~ /^incus-.*_<\/var\/lib\/incus>$/
}

function expected_path_rule(k, s, u, au, e, pid) {
  if (!is_daemon_auid(au) || u != "0") {
    return ""
  }
  if (k == "secrets_access") {
    # Host boot/activation decrypts /var/lib/sops-nix/key.txt via sops-install-secrets.
    if (s == "openat" && nix_store_path(e, "sops-install-secrets-[^/]+/bin/sops-install-secrets$")) {
      return "sops-key"
    }
    # InaccessiblePaths=/etc/nixos-secrets stats and opens the bind-mounted
    # host directory itself inside mount-rootfs to overmount it.
    if ((s == "newfstatat" || s == "openat") && nix_store_path(e, "systemd-[^/]+/lib/systemd/systemd-executor$")) {
      return "systemd-mount-secrets"
    }
  }
  if (k == "persistence" && (pid in boot_installer_pid)) {
    return "boot-installer"
  }
  return ""
}

function is_expected(k, s, suc, u, au, e, subj,    is_daemon, is_guest) {
  is_daemon = is_daemon_auid(au)
  is_guest = is_guest_uid(u)

  if (k == "fileless_exec") {
    return s != "execveat" && ( \
      nix_store_path(e, "systemd-[^/]+/") || \
      nix_store_path(e, "dbus-broker-[^/]+/bin/dbus-broker(-launch)?$") || \
      (is_daemon && ( \
        nix_store_path(e, "incus-[^/]+/bin/incusd$") || \
        (is_guest && nix_store_path(e, "erlang-[^/]+/lib/erlang/erts-[^/]+/bin/beam\\.smp$")))))
  }

  if (k == "kernel_exploit_attempt") {
    return s == "bpf" && suc == "no" && ( \
      nix_store_path(e, "systemd-[^/]+/lib/systemd/systemd$") || \
      (is_daemon && nix_store_path(e, "incus-[^/]+/bin/incusd$")))
  }

  if (k in path_watch) {
    # Unprivileged Incus guests have an isolated mount namespace, so path-watch
    # hits from uid >= 100000 are Btrfs cross-subvolume inode collisions.
    return is_guest
  }

  if (k == "packet_sniff") {
    return is_daemon && ( \
      (is_guest && nix_store_path(e, "dhcpcd-[^/]+/bin/dhcpcd$")) || \
      nix_store_path(e, "systemd-[^/]+/lib/systemd/systemd-networkd$"))
  }

  if (k == "container_escape") {
    return nix_store_path(e, "systemd-[^/]+/lib/systemd/") || \
      (is_daemon && ( \
        nix_store_path(e, "nix-[^/]+/bin/nix$") || \
        (nix_store_path(e, "incus-[^/]+/bin/incusd$") && \
          (!is_guest || (is_guest_root_uid(u + 0) && subj == "unconfined"))) || \
        (!is_guest && ( \
          nix_store_path(e, "lxcfs-[^/]+/bin/lxcfs$") || \
          nix_store_path(e, "fuse-[^/]+/bin/fusermount3$") || \
          nix_store_path(e, "util-linux-[^/]+/bin/u?mount$"))) || \
        (is_guest && ( \
          nix_store_path(e, "systemd-[^/]+/bin/systemd-machine-id-setup$") || \
          nix_store_path(e, "sops-install-secrets-[^/]+/bin/sops-install-secrets$"))))) || \
      (s == "chroot" && nix_store_path(e, "openssh-[^/]+/libexec/sshd-auth$"))
  }

  if (k == "priv_esc") {
    # Suppress redundant setres*id from doas so each elevation alerts once on setuid.
    return nix_store_path(e, "openssh-[^/]+/libexec/sshd-session$") || \
      nix_store_path(e, "systemd-[^/]+/lib/systemd/systemd-executor$") || \
      (s ~ /^setres[ug]id$/ && nix_store_path(e, "doas-[^/]+/bin/doas$"))
  }

  if (k == "namespace_change") {
    return nix_store_path(e, "systemd-[^/]+/lib/systemd/systemd-executor$") || \
      (is_daemon && is_guest && ( \
        nix_store_path(e, "nix-[^/]+/bin/nix$") || \
        (s == "setns" && nix_store_path(e, "systemd-[^/]+/lib/systemd/systemd$")) || \
        nix_store_path(e, "systemd-[^/]+/bin/systemd-machine-id-setup$")))
  }

  if (k == "hostname_change") {
    return s == "sethostname" && is_daemon && is_guest && ( \
      nix_store_path(e, "incus-[^/]+/bin/incusd$") || \
      nix_store_path(e, "systemd-[^/]+/lib/systemd/systemd$"))
  }

  return 0
}

function handle_boot_installer_execve(id, line,    kind, pid, argc) {
  kind = exec_boot_kind[id]
  pid = exec_boot_pid[id]
  delete exec_boot_kind[id]
  delete exec_boot_pid[id]
  argc = field(line, "argc")
  if (kind == "grub" && argc == "4" && \
      nix_store_path(field(line, "a1"), "install-grub\\.pl$") && \
      nix_store_path(field(line, "a2"), "grub-config\\.xml$") && \
      nix_store_path(field(line, "a3"), "nixos-system-[^/]+$")) {
    boot_installer_pid[pid] = 1
  } else if (kind == "systemd-boot" && argc == "4" && \
      field(line, "a1") == "-B" && \
      nix_store_path(field(line, "a2"), "systemd-boot/bin/systemd-boot$") && \
      nix_store_path(field(line, "a3"), "nixos-system-[^/]+$")) {
    boot_installer_pid[pid] = 1
  }
}

function check_exec(s, suc, u, au, c, e,    uid_num, is_daemon, is_guest, is_nonroot_service) {
  if (suc != "yes") {
    return
  }
  is_daemon = is_daemon_auid(au)
  is_guest = is_guest_uid(u)

  # Fail closed if exe is missing on a successful execve.
  if (e !~ /^\/nix\/store\//) {
    if (e ~ /^\/run\/wrappers\/wrappers\.[^\/]+\/(doas|unix_chkpwd|newuidmap|newgidmap)$/) {
      return
    }
    if (!is_daemon && !is_guest && e ~ /^\/home\/me\/infra\/tofu\/\.terraform\/providers\//) {
      return
    }
    record_syscall("untrusted_exec", s, c, e)
    return
  }

  # Match comm rather than exe so NixOS shebang wrappers (whose comm is the
  # script basename) do not trigger. sh (eturnal/Erlang startup) and curl
  # (tuwunel/sygnal) are excluded to avoid routine service noise.
  if (u ~ /^[0-9]+$/) {
    uid_num = u + 0
    is_nonroot_service = (is_guest && !is_guest_root_uid(uid_num)) || \
      (!is_guest && uid_num > 0 && is_daemon)
    if (is_nonroot_service && c ~ /^(bash|dash|zsh|ash|nc|ncat|socat|wget|ssh|scp|sftp|python|python3|perl|ruby)$/) {
      record_syscall("suspicious_exec", s, c, e)
    }
  }
}

function record(kind, detail) {
  counts[kind " " detail]++
}

function syscall_entry(kind, s, c, e) {
  return kind " " sprintf("syscall=%s comm=%s exe=%s", or_q(s), or_q(c), or_q(e))
}

function record_syscall(kind, s, c, e) {
  counts[syscall_entry(kind, s, c, e)]++
}

{
  if (!match($0, /msg=audit\(([0-9]+)\.[0-9]+:([0-9]+)\)/, t)) {
    next
  }
  ts = t[1] + 0
  if (ts < cutoff - lookback || (until > 0 && ts >= until)) {
    next
  }
  in_window = (ts >= cutoff)
  event_id = t[1] ":" t[2]

  if ($0 ~ /^type=EXECVE /) {
    if (event_id in exec_boot_kind) {
      handle_boot_installer_execve(event_id, $0)
    }
    next
  }

  if ($0 ~ /^type=SECCOMP /) {
    if (in_window) {
      record_syscall("SECCOMP", field($0, "SYSCALL"), field($0, "comm"), field($0, "exe"))
    }
    next
  }

  if ($0 ~ /^type=AVC /) {
    if (in_window && field($0, "apparmor") == "DENIED") {
      avc_op = field($0, "operation")
      avc_profile = field($0, "profile")
      if (!is_expected_avc(avc_op, avc_profile)) {
        record("APPARMOR_DENIED", sprintf("op=%s comm=%s profile=%s", or_q(avc_op), or_q(field($0, "comm")), or_q(avc_profile)))
      }
    }
    next
  }

  if ($0 ~ /^type=SYSCALL /) {
    key = field($0, "key")
    if (key == "exec") {
      suc = field($0, "success")
      uid = field($0, "uid")
      auid = field($0, "auid")
      exe = field($0, "exe")
      if (suc == "yes") {
        pid = field($0, "pid")
        if (pid != "") {
          delete boot_installer_pid[pid]
          if (is_daemon_auid(auid) && uid == "0") {
            if (nix_store_path(exe, "perl-[^/]+/bin/perl$")) {
              exec_boot_kind[event_id] = "grub"
              exec_boot_pid[event_id] = pid
            } else if (nix_store_path(exe, "python3?-[^/]+/bin/python3(\\.[0-9]+)?$")) {
              exec_boot_kind[event_id] = "systemd-boot"
              exec_boot_pid[event_id] = pid
            }
          }
        }
      }
      if (in_window) {
        check_exec(field($0, "SYSCALL"), suc, uid, auid, field($0, "comm"), exe)
      }
      next
    }
    if (!in_window || !(key in watched)) {
      next
    }

    sys = field($0, "SYSCALL")
    exe = field($0, "exe")
    uid = field($0, "uid")
    auid = field($0, "auid")
    if (is_expected(key, sys, field($0, "success"), uid, auid, exe, field($0, "subj"))) {
      next
    }
    if (key in path_watch) {
      pending[event_id] = syscall_entry(key, sys, field($0, "comm"), exe)
      path_rule = expected_path_rule(key, sys, uid, auid, exe, field($0, "pid"))
      if (path_rule != "") {
        ev_path_rule[event_id] = path_rule
      }
    } else {
      record_syscall(key, sys, field($0, "comm"), exe)
    }
    next
  }

  if (!(event_id in pending)) {
    next
  }

  # Btrfs path watches match by (superblock, inode) and collide across
  # subvolumes. Suppress only when every PATH stays within non-root subvolumes
  # so symlinks or ".." traversal on the host root cannot bypass detection.
  if ($0 ~ /^type=PATH /) {
    path_name = field($0, "name")
    if (path_name != "" && path_name != "(null)") {
      track_all_paths(ev_other_subvol, event_id, path_under(path_name, "^/(nix|var/lib/incus(-storage)?)/"))
      if (event_id in ev_path_rule) {
        track_all_paths(ev_path_rule_ok, event_id, matches_path_rule(ev_path_rule[event_id], path_name))
      }
    }
  }
}

END {
  for (id in pending) {
    if (!ev_other_subvol[id] && !ev_path_rule_ok[id]) {
      counts[pending[id]]++
    }
  }

  PROCINFO["sorted_in"] = "@val_num_desc"
  n = 0
  total = length(counts)
  for (entry in counts) {
    if (++n > 20) {
      printf "... and %d more distinct event(s)\n", total - 20
      break
    }
    printf "%dx %s\n", counts[entry], entry
  }
}
