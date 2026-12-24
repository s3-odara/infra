{
  config,
  lib,
  pkgs,
  ...
}:

let
  inetRules =
    protos:
    let
      families = [ "inet" ] ++ lib.optional config.networking.enableIPv6 "inet6";
    in
    lib.concatMapStringsSep "\n" ({ family, proto }: "network ${family} ${proto},") (
      lib.cartesianProduct {
        family = families;
        proto = protos;
      }
    );

  # Under systemd mount namespace isolation, sockets under /run appear as
  # disconnected paths (systemd/...) and are re-rooted at / by attach_disconnected.
  systemdSocketRules = ''
    /{,run/}systemd/journal/dev-log w,
    /{,run/}systemd/journal/socket w,
    /{,run/}systemd/notify w,
  '';

  nixDaemonCacheDir = config.systemd.services.nix-daemon.serviceConfig.CacheDirectory;

  mkProfile =
    name:
    {
      binary ? null,
      rules,
      extraFlags ? [ ],
      state ? "enforce",
    }:
    let
      binaryClause = lib.optionalString (binary != null) " ${binary}";
      flags = [ "attach_disconnected" ] ++ extraFlags;
      flagsClause = " flags=(${lib.concatStringsSep ", " flags})";
    in
    {
      inherit state;
      profile = ''
        abi <abi/5.0>,
        include <tunables/global>

        profile ${name}${binaryClause}${flagsClause} {
          include <abstractions/base>

          /nix/store/** mr,

          # Explicit audit deny stays enforced and emits DENIED alerts even
          # if a profile is switched to complain mode or a broader rule is added.
          audit deny /etc/nixos-secrets/{,**} mrwklx,
          audit deny /var/lib/sops-nix/{,**} mrwklx,
          audit deny /{,run/}secrets{,.d}/{,**} mrwklx,

        ${rules}
        }
      '';
    };
in
{
  security.apparmor = {
    enable = true;

    policies = lib.mapAttrs mkProfile {
      # Unbound parses untrusted DNS responses directly on the host.
      unbound = {
        binary = "${config.services.unbound.package}/bin/unbound";
        rules = ''
          include <abstractions/nameservice>
          include <abstractions/openssl>

          capability net_bind_service,

          ${inetRules [
            "dgram"
            "stream"
          ]}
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
          owner @{PROC}/@{pid}/** r,
        '';
      };

      # chronyd parses untrusted NTP/NTS traffic directly on the host.
      chronyd = {
        binary = "${config.services.chrony.package}/bin/chronyd";
        rules = ''
          include <abstractions/nameservice>
          include <abstractions/ssl_certs>

          capability chown,
          capability dac_override,
          capability setgid,
          capability setuid,
          capability sys_time,

          ${inetRules [
            "dgram"
            "stream"
          ]}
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

      # systemd-journal-remote parses untrusted journal streams from Incus guests
      # over incusbr0:19532 directly on the host.
      systemd-journal-remote = {
        binary = "${config.systemd.package}/lib/systemd/systemd-journal-remote";
        # mediate_deleted lets O_TMPFILE journal rotation linkat() match /var/log/journal/remote/**.
        extraFlags = [ "mediate_deleted" ];
        rules = ''
          # Guest journal uploads traverse the IPv4-only incusbr0 bridge.
          network inet stream,
          network unix dgram,
          network unix stream,

          signal (receive) set=(hup, int, term) peer=unconfined,

          ${systemdSocketRules}
          /etc/machine-id r,
          /etc/systemd/journal-remote.conf r,
          /etc/systemd/journal-remote.conf.d/{,**} r,
          /var/log/journal/remote/ rw,
          /var/log/journal/remote/** mrwkl,
          @{PROC}/cmdline r,
          @{PROC}/sys/kernel/osrelease r,
          @{PROC}/sys/kernel/random/boot_id r,
          owner @{PROC}/@{pid}/** r,
        '';
      };

      # nix-daemon is invoked via the multi-call nix binary, so attach this
      # unattached named profile explicitly through systemd AppArmorProfile=
      # without confining interactive CLI nix invocations.
      nix-daemon = {
        rules = ''
          include <abstractions/nameservice>
          include <abstractions/ssl_certs>

          capability chown,
          capability dac_override,
          capability dac_read_search,
          capability fowner,
          capability sys_admin,
          capability sys_ptrace,

          ${inetRules [
            "dgram"
            "stream"
          ]}
          network netlink raw,
          network unix dgram,
          network unix stream,

          signal (receive) set=(hup, int, term) peer=unconfined,
          signal (send, receive) peer=nix-daemon,

          # GC findRuntimeRoots() inspects /proc/<pid>/{exe,fd,maps} of peers.
          ptrace (read) peer=**,

          # Worker mount namespaces bind-mount /nix/store onto itself and remount it
          # writable while preserving host mount flags (nosuid, nodev, noatime).
          mount options=(rw, bind) /nix/store/ -> /nix/store/,
          remount options in (rw, ro, nosuid, nodev, noatime, bind) /nix/store/,
          mount options=(rw, rslave) -> /,
          mount options=(rw, rprivate) -> /,

          ${systemdSocketRules}
          # Disconnected nsfs (/proc/self/ns/mnt) and /proc/self/root resolve to /.
          / r,
          /etc/nix/{,**} r,
          /etc/ssl/{,**} r,
          /etc/static/{,**} r,
          /nix/ r,
          /nix/** mrwkl,
          /run/nix/{,**} rwkl,
          /run/booted-system/** r,
          /run/current-system/** r,
          /{var/,}tmp/{,**} rwkl,
          /var/cache/${nixDaemonCacheDir}/{,**} rwkl,
          /root/{,**} r,
          /home/{,**} r,
          @{PROC}/ r,
          @{PROC}/@{pid}/** r,
          @{PROC}/sys/** r,
        '';
      };
    };
  };

  systemd.services.nix-daemon = {
    after = [ "apparmor.service" ];
    serviceConfig.AppArmorProfile = "nix-daemon";
  };
}
