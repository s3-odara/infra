BEGIN {
  INCUS_IDMAP_MIN_UID = 100000
  INCUS_IDMAP_BASE = 1000000
  INCUS_IDMAP_SIZE = 65536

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

function is_other_subvol_path(p) {
  return p ~ /^\/(nix|var\/lib\/incus(-storage)?)\// && p !~ /(^|\/)\.\.(\/|$)/
}

function or_q(v) {
  return v != "" ? v : "?"
}

function nix_exe(e, pat) {
  return e ~ ("^/nix/store/[^/]+-" pat)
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

function is_expected(k, s, suc, u, au, e,    is_daemon, is_guest) {
  is_daemon = is_daemon_auid(au)
  is_guest = is_guest_uid(u)

  if (k == "fileless_exec") {
    return s != "execveat" && ( \
      nix_exe(e, "systemd-[^/]+/") || \
      nix_exe(e, "dbus-broker-[^/]+/bin/dbus-broker(-launch)?$") || \
      (is_daemon && ( \
        nix_exe(e, "incus-[^/]+/bin/incusd$") || \
        (is_guest && nix_exe(e, "erlang-[^/]+/lib/erlang/erts-[^/]+/bin/beam\\.smp$")))))
  }

  if (k == "kernel_exploit_attempt") {
    return s == "bpf" && suc == "no" && ( \
      nix_exe(e, "systemd-[^/]+/lib/systemd/systemd$") || \
      (is_daemon && nix_exe(e, "incus-[^/]+/bin/incusd$")))
  }

  if (k in path_watch) {
    # Unprivileged Incus guests have an isolated mount namespace, so path-watch
    # hits from uid >= 100000 are Btrfs cross-subvolume inode collisions.
    return is_guest
  }

  if (k == "packet_sniff") {
    return is_daemon && ( \
      (is_guest && nix_exe(e, "dhcpcd-[^/]+/bin/dhcpcd$")) || \
      nix_exe(e, "systemd-[^/]+/lib/systemd/systemd-networkd$"))
  }

  if (k == "container_escape") {
    return nix_exe(e, "systemd-[^/]+/lib/systemd/") || \
      (is_daemon && ( \
        nix_exe(e, "nix-[^/]+/bin/nix$") || \
        (!is_guest && ( \
          nix_exe(e, "incus-[^/]+/bin/incusd$") || \
          nix_exe(e, "lxcfs-[^/]+/bin/lxcfs$") || \
          nix_exe(e, "fuse-[^/]+/bin/fusermount3$") || \
          nix_exe(e, "util-linux-[^/]+/bin/u?mount$"))) || \
        (is_guest && ( \
          nix_exe(e, "systemd-[^/]+/bin/systemd-machine-id-setup$") || \
          nix_exe(e, "sops-install-secrets-[^/]+/bin/sops-install-secrets$"))))) || \
      (s == "chroot" && nix_exe(e, "openssh-[^/]+/libexec/sshd-auth$"))
  }

  if (k == "priv_esc") {
    # Suppress redundant setres*id from doas so each elevation alerts once on setuid.
    return nix_exe(e, "openssh-[^/]+/libexec/sshd-session$") || \
      nix_exe(e, "systemd-[^/]+/lib/systemd/systemd-executor$") || \
      (s ~ /^setres[ug]id$/ && nix_exe(e, "doas-[^/]+/bin/doas$"))
  }

  if (k == "namespace_change") {
    return nix_exe(e, "systemd-[^/]+/lib/systemd/systemd-executor$") || \
      (is_daemon && is_guest && ( \
        nix_exe(e, "nix-[^/]+/bin/nix$") || \
        (s == "setns" && nix_exe(e, "systemd-[^/]+/lib/systemd/systemd$")) || \
        nix_exe(e, "systemd-[^/]+/bin/systemd-machine-id-setup$")))
  }

  if (k == "hostname_change") {
    return s == "sethostname" && is_daemon && is_guest && ( \
      nix_exe(e, "incus-[^/]+/bin/incusd$") || \
      nix_exe(e, "systemd-[^/]+/lib/systemd/systemd$"))
  }

  return 0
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
  if (!match($0, /msg=audit\(([0-9]+)\.[0-9]+:([0-9]+)\)/, t) || t[1] + 0 < cutoff || (until > 0 && t[1] + 0 >= until)) {
    next
  }
  event_id = t[1] ":" t[2]

  if ($0 ~ /^type=SECCOMP /) {
    record_syscall("SECCOMP", field($0, "SYSCALL"), field($0, "comm"), field($0, "exe"))
    next
  }

  if ($0 ~ /^type=AVC /) {
    if (field($0, "apparmor") == "DENIED") {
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
      check_exec(field($0, "SYSCALL"), field($0, "success"), field($0, "uid"), field($0, "auid"), field($0, "comm"), field($0, "exe"))
      next
    }
    if (!(key in watched)) {
      next
    }

    sys = field($0, "SYSCALL")
    exe = field($0, "exe")
    uid = field($0, "uid")
    auid = field($0, "auid")
    if (is_expected(key, sys, field($0, "success"), uid, auid, exe)) {
      next
    }
    if (key in path_watch) {
      pending[event_id] = syscall_entry(key, sys, field($0, "comm"), exe)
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
      if (!is_other_subvol_path(path_name)) {
        ev_other_subvol[event_id] = 0
      } else if (!(event_id in ev_other_subvol)) {
        ev_other_subvol[event_id] = 1
      }
    }
  }
}

END {
  for (id in pending) {
    if (!ev_other_subvol[id]) {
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
