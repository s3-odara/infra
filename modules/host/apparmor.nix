{
  config,
  lib,
  pkgs,
  ...
}:

let
  inet6Rules = lib.optionalString config.networking.enableIPv6 ''
    network inet6 dgram,
    network inet6 stream,
  '';

  # Under systemd mount namespace isolation, sockets under /run appear as
  # disconnected paths (systemd/...) and are re-rooted at / by attach_disconnected.
  systemdSocketRules = ''
    /{,run/}systemd/journal/dev-log w,
    /{,run/}systemd/notify w,
  '';

  mkProfile =
    name:
    {
      binary,
      rules,
      flags ? [ ],
      state ? "enforce",
    }:
    let
      flagsClause = lib.optionalString (flags != [ ]) " flags=(${lib.concatStringsSep ", " flags})";
    in
    {
      inherit state;
      profile = ''
        abi <abi/5.0>,
        include <tunables/global>

        profile ${name} ${binary}${flagsClause} {
          include <abstractions/base>

          /nix/store/** mr,

          # Explicit audit deny stays enforced and emits DENIED alerts even
          # if a profile is switched to complain mode or a broader rule is added.
          audit deny /etc/nixos-secrets/{,**} mrwklx,
          audit deny /var/lib/sops-nix/{,**} mrwklx,

        ${rules}
        }
      '';
    };
in
{
  security.apparmor = {
    enable = true;

    policies = lib.mapAttrs mkProfile {
      # lxcfs mounts /var/lib/lxcfs in the host mount namespace, so systemd cannot
      # isolate its filesystem view. Confine its paths and mount targets here.
      # NixOS's virtualisation.lxc.lxcfs module has no package option and uses pkgs.lxcfs.
      lxcfs = {
        binary = "${pkgs.lxcfs}/bin/lxcfs";
        flags = [ "attach_disconnected" ];
        # Keep in complain mode until container /proc reads, umount ix, and a
        # full reboot confirm zero ALLOWED records.
        state = "complain";
        rules = ''
          capability dac_override,
          capability dac_read_search,
          capability setgid,
          capability setuid,
          capability sys_admin,
          capability sys_chroot,
          capability sys_ptrace,

          network unix dgram,
          network unix stream,

          signal (receive) set=(hup, int, term, usr1) peer=unconfined,

          # FUSE mount plus private cgroupfs setup/teardown via pivot_root.
          mount options=(rw, nosuid, nodev) fstype=fuse.lxcfs -> /var/lib/lxcfs/,
          mount options=(rw, rslave) -> /,
          mount options=(rw, rprivate) -> /,
          mount options=(rw, bind) / -> /run/lxcfs/root/,
          mount options=(rw, bind) /run/ -> /run/lxcfs/root/run/,
          mount options=(rw, move) /run/lxcfs/controllers/ -> /run/lxcfs/root/run/lxcfs/controllers/,
          mount options=(rw, rbind) -> /run/lxcfs/**,
          mount fstype=tmpfs -> /run/lxcfs/**,
          mount fstype=cgroup2 -> /run/lxcfs/**,
          umount /,
          umount /var/lib/lxcfs/,
          umount /run/lxcfs/**,
          pivot_root oldroot=/run/lxcfs/** /run/lxcfs/**,

          ${pkgs.fuse3}/bin/fusermount3 ix,
          ${pkgs.util-linuxMinimal.mount}/bin/{mount,umount} ix,

          # Detached cgroup2 hierarchy reads after pivot_root + umount("/").
          / r,
          /system.slice/** r,

          /dev/fuse rw,
          /etc/fuse.conf r,
          /etc/mtab r,
          /run/lxcfs.pid rwk,
          /run/lxcfs/ rw,
          /run/lxcfs/** rw,
          /run/mount/utab* rwk,
          /sys/devices/system/cpu/** r,
          /sys/devices/system/node/** r,
          /sys/fs/cgroup/** r,
          /var/lib/lxcfs/ rw,
          /var/lib/lxcfs/** rw,
          @{PROC}/** r,
        '';
      };

      # Unbound parses untrusted DNS responses directly on the host.
      unbound = {
        binary = "${config.services.unbound.package}/bin/unbound";
        flags = [ "attach_disconnected" ];
        rules = ''
          include <abstractions/nameservice>
          include <abstractions/openssl>

          capability net_bind_service,

          network inet dgram,
          network inet stream,
          ${inet6Rules}
          network netlink raw,
          network unix dgram,
          network unix stream,

          signal (receive) set=(hup, int, quit, term) peer=unconfined,

          ${systemdSocketRules}
          /etc/unbound/ r,
          /etc/unbound/** r,
          /run/unbound/ rw,
          /run/unbound/** rwk,
          /var/lib/unbound/ rw,
          /var/lib/unbound/** rwk,
          @{PROC}/sys/kernel/random/boot_id r,
          @{PROC}/sys/net/core/rmem_max r,
          @{PROC}/sys/net/core/wmem_max r,
          owner @{PROC}/@{pid}/** r,
        '';
      };

      # chronyd parses untrusted NTP/NTS traffic directly on the host.
      chronyd = {
        binary = "${config.services.chrony.package}/bin/chronyd";
        flags = [ "attach_disconnected" ];
        rules = ''
          include <abstractions/nameservice>
          include <abstractions/ssl_certs>

          capability chown,
          capability dac_override,
          capability setgid,
          capability setuid,
          capability sys_resource,
          capability sys_time,

          network inet dgram,
          network inet stream,
          ${inet6Rules}
          network unix dgram,
          network unix stream,

          signal (receive) set=(hup, int, term) peer=unconfined,

          ${systemdSocketRules}
          /run/chrony/ rw,
          /run/chrony/** rwk,
          /var/lib/chrony/ rw,
          /var/lib/chrony/** rwk,
          owner @{PROC}/@{pid}/** r,
        '';
      };
    };
  };
}
