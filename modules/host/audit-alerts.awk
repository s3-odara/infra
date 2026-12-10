BEGIN {
  split("proc_inject audit_tamper time_change fileless_exec kernel_exploit_attempt secrets_access packet_sniff container_escape", tmp)
  for (i in tmp) {
    watched[tmp[i]] = 1
  }
  delete counts
  delete pending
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

function decode_proctitle(raw,    out, i, len, byte) {
  if (raw == "" || raw !~ /^[0-9A-Fa-f]+$/ || length(raw) % 2 != 0) {
    return raw
  }
  out = ""
  len = length(raw)
  for (i = 1; i <= len; i += 2) {
    byte = strtonum("0x" substr(raw, i, 2))
    out = out (byte == 0 ? " " : sprintf("%c", byte))
  }
  return out
}

function is_other_subvol_path(p) {
  return p ~ /^\/(nix|var\/lib\/incus(-storage)?)\// && p !~ /(^|\/)\.\.(\/|$)/
}

function is_nixos_perl_script(e, pt, pat) {
  return nix_exe(e, "perl-[^/]+/bin/perl$") && \
    pt ~ ("^/nix/store/[^/]+-perl-[^/]+-env/bin/perl (-w )?/nix/store/[^/]+-" pat "( |$)")
}

function or_q(v) {
  return v != "" ? v : "?"
}

function nix_exe(e, pat) {
  return e ~ ("^/nix/store/[^/]+-" pat)
}

function is_expected_avc(op, profile) {
  # Unprivileged Incus container systemd units probe restricted mounts under
  # their container AppArmor profile during startup and oneshot sandboxing.
  return op == "mount" && profile ~ /^incus-.*_<\/var\/lib\/incus>$/
}

function is_expected(k, s, suc, u, au, e,    is_daemon, is_host_root_daemon) {
  is_daemon = (au == "4294967295")
  is_host_root_daemon = (u == "0" && is_daemon)

  if (k == "fileless_exec") {
    return s != "execveat" && ( \
      nix_exe(e, "systemd-[^/]+/") || \
      nix_exe(e, "dbus-broker-[^/]+/bin/dbus-broker(-launch)?$") || \
      (is_daemon && ( \
        nix_exe(e, "incus-[^/]+/bin/incusd$") || \
        nix_exe(e, "erlang-[^/]+/lib/erlang/erts-[^/]+/bin/beam\\.smp$"))))
  }

  if (k == "kernel_exploit_attempt") {
    return s == "bpf" && suc == "no" && ( \
      nix_exe(e, "systemd-[^/]+/lib/systemd/systemd$") || \
      (is_daemon && nix_exe(e, "incus-[^/]+/bin/incusd$")))
  }

  if (k == "secrets_access" || k == "audit_tamper") {
    # Unprivileged Incus guests have an isolated mount namespace, so path-watch
    # hits from uid >= 100000 are Btrfs cross-subvolume inode collisions.
    if (u ~ /^[0-9]+$/ && u + 0 >= 100000) {
      return 1
    }
  }

  if (k == "secrets_access") {
    return is_host_root_daemon && nix_exe(e, "sops-[^/]+/bin/sops$")
  }

  if (k == "packet_sniff") {
    return is_daemon && ( \
      nix_exe(e, "dhcpcd-[^/]+/bin/dhcpcd$") || \
      nix_exe(e, "systemd-[^/]+/lib/systemd/systemd-networkd$"))
  }

  if (k == "container_escape") {
    return nix_exe(e, "systemd-[^/]+/(lib/systemd/|bin/systemd-machine-id-setup$)") || \
      (is_daemon && ( \
        nix_exe(e, "incus-[^/]+/bin/incusd$") || \
        nix_exe(e, "lxcfs-[^/]+/bin/lxcfs$") || \
        nix_exe(e, "fuse-[^/]+/bin/fusermount3$") || \
        nix_exe(e, "sops-install-secrets-[^/]+/bin/sops-install-secrets$") || \
        nix_exe(e, "nix-[^/]+/bin/nix$") || \
        nix_exe(e, "util-linux-[^/]+/bin/u?mount$"))) || \
      (s == "chroot" && nix_exe(e, "openssh-[^/]+/libexec/sshd-auth$"))
  }

  return 0
}

function is_expected_context(id,    k, u, au, e, pt, n, i, raw, all_other_subvol, has_sops_key, is_host_root_daemon) {
  k = ev_key[id]
  u = ev_uid[id]
  au = ev_auid[id]
  e = ev_exe[id]
  pt = ev_proctitle[id]
  n = ev_path_count[id] + 0
  is_host_root_daemon = (u == "0" && au == "4294967295")

  # Btrfs path watches match by (superblock, inode) and collide across
  # subvolumes. Suppress only when every PATH stays within non-root subvolumes
  # so symlinks or ".." traversal on the host root cannot bypass detection.
  has_sops_key = 0
  if (n > 0) {
    all_other_subvol = 1
    for (i = 1; i <= n; i++) {
      raw = ev_path[id, i]
      if (!is_other_subvol_path(raw)) {
        all_other_subvol = 0
      }
      if (raw ~ /(^|\/)key\.txt$/) {
        has_sops_key = 1
      }
    }
    if (all_other_subvol) {
      return 1
    }
  }

  if (k == "secrets_access") {
    # Kernel PROCTITLE truncation cuts update-users-groups.pl to "update-users".
    if (is_host_root_daemon && n > 0 && !has_sops_key && \
        is_nixos_perl_script(e, pt, "(setup-etc\\.pl|update-users)")) {
      return 1
    }
  }

  if (k == "audit_tamper") {
    if (is_host_root_daemon && is_nixos_perl_script(e, pt, "setup-etc\\.pl")) {
      return 1
    }
  }

  return 0
}

function record(kind, detail) {
  counts[kind " " detail]++
}

function record_syscall(kind, s, c, e) {
  record(kind, sprintf("syscall=%s comm=%s exe=%s", or_q(s), or_q(c), or_q(e)))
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
    if (key == "secrets_access" || key == "audit_tamper") {
      pending[event_id] = 1
      ev_key[event_id] = key
      ev_sys[event_id] = sys
      ev_comm[event_id] = field($0, "comm")
      ev_exe[event_id] = exe
      ev_uid[event_id] = uid
      ev_auid[event_id] = auid
    } else {
      record_syscall(key, sys, field($0, "comm"), exe)
    }
    next
  }

  if (!(event_id in pending)) {
    next
  }

  if ($0 ~ /^type=PATH /) {
    path_name = field($0, "name")
    if (path_name != "" && path_name != "(null)") {
      ev_path[event_id, ++ev_path_count[event_id]] = path_name
    }
  } else if ($0 ~ /^type=PROCTITLE /) {
    ev_proctitle[event_id] = decode_proctitle(field($0, "proctitle"))
  }
}

END {
  for (id in pending) {
    if (!is_expected_context(id)) {
      record_syscall(ev_key[id], ev_sys[id], ev_comm[id], ev_exe[id])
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
