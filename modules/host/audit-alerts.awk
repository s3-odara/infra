BEGIN {
  split("proc_inject audit_tamper time_change fileless_exec kernel_exploit_attempt secrets_access packet_sniff container_escape", tmp)
  for (i in tmp) {
    watched[tmp[i]] = 1
  }
  delete counts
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

function nix_exe(e, pat) {
  return e ~ ("^/nix/store/[^/]+-" pat)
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

  if (k == "secrets_access") {
    return is_host_root_daemon && nix_exe(e, "sops-[^/]+/bin/sops$")
  }

  if (k == "packet_sniff") {
    return is_daemon && ( \
      nix_exe(e, "dhcpcd-[^/]+/bin/dhcpcd$") || \
      nix_exe(e, "systemd-[^/]+/lib/systemd/systemd-networkd$"))
  }

  if (k == "container_escape") {
    return nix_exe(e, "systemd-[^/]+/lib/systemd/") || \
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

function record(kind, s, c, e) {
  counts[kind "\t" (s != "" ? s : "?") "\t" (c != "" ? c : "?") "\t" (e != "" ? e : "?")]++
}

{
  if (!match($0, /msg=audit\(([0-9]+)\./, t) || t[1] + 0 < cutoff) {
    next
  }

  if ($0 ~ /^type=SECCOMP /) {
    record("SECCOMP", field($0, "SYSCALL"), field($0, "comm"), field($0, "exe"))
    next
  }

  if ($0 !~ /^type=SYSCALL /) {
    next
  }

  key = field($0, "key")
  if (!(key in watched)) {
    next
  }

  sys = field($0, "SYSCALL")
  exe = field($0, "exe")
  if (!is_expected(key, sys, field($0, "success"), field($0, "uid"), field($0, "auid"), exe)) {
    record(key, sys, field($0, "comm"), exe)
  }
}

END {
  PROCINFO["sorted_in"] = "@val_num_desc"
  n = 0
  total = length(counts)
  for (entry in counts) {
    if (++n > 20) {
      printf "... and %d more distinct event(s)\n", total - 20
      break
    }
    split(entry, p, "\t")
    printf "%dx %s syscall=%s comm=%s exe=%s\n", counts[entry], p[1], p[2], p[3], p[4]
  }
}
