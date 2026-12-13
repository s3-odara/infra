{
  config,
  guestName,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.infra.guest.backup;
  topology = import ../topology.nix;
  maintenanceSchedule = import ../maintenance-schedule.nix;
  systemdHardening = import ../systemd-hardening.nix;
  ageRecipient = config.infra.guest.secrets.ageRecipient;
  r2Endpoint = "https://6ecd930c8cd4dc63f87c9398762626e8.r2.cloudflarestorage.com";
  resticRepository = "s3:${r2Endpoint}/${cfg.name}/${cfg.resticSubpath}";
  resticCacheName = "restic-backups-${cfg.name}";
  resticCacheDir = "/var/cache/${resticCacheName}";
  lockDir = "/run/infra-backup";
  lockFile = "${lockDir}/${cfg.name}.lock";

  # Single lock wrapper shared by both daily Restic backups and monthly archive
  # jobs so locking policy is defined once per guest.
  runUnderLock =
    if cfg.lock.mode == "stop-service" then
      pkgs.writeShellScript "backup-lock-${cfg.name}" ''
        set -euo pipefail
        exec 9>${lib.escapeShellArg lockFile}
        ${pkgs.util-linux}/bin/flock 9
        cleanup() {
          ${pkgs.systemd}/bin/systemctl start ${lib.escapeShellArg cfg.lock.unit} >&2
        }
        trap cleanup EXIT
        ${pkgs.systemd}/bin/systemctl stop ${lib.escapeShellArg cfg.lock.unit} >&2
        "$@"
      ''
    else if cfg.lock.mode == "shared-file" then
      pkgs.writeShellScript "backup-lock-${cfg.name}" ''
        set -euo pipefail
        # Open read-only so backups never create a root-owned lock file or
        # initialize missing service state.
        exec 9<${lib.escapeShellArg cfg.lock.path}
        ${pkgs.util-linux}/bin/flock --shared --timeout ${toString cfg.lock.timeout} 9
        exec "$@"
      ''
    else
      null;

  resticExcludeFile = pkgs.writeText "restic-excludes-${cfg.name}" (
    lib.concatStringsSep "\n" cfg.daily.exclude
  );

  resticBackupCmd = lib.concatStringsSep " " (
    [
      (lib.getExe pkgs.restic)
      "backup"
    ]
    ++ lib.optional (cfg.daily.exclude != [ ]) "--exclude-file=${resticExcludeFile}"
    ++ map lib.escapeShellArg cfg.daily.paths
  );

  dailyBackupScript = pkgs.writeShellScript "daily-backup-${cfg.name}" ''
    set -euo pipefail
    ${lib.getExe pkgs.restic} cat config >/dev/null 2>&1 || ${lib.getExe pkgs.restic} init
    ${lib.optionalString (runUnderLock != null) "${runUnderLock} "}${resticBackupCmd}
    ${lib.getExe pkgs.restic} forget --prune --keep-daily 14 --keep-weekly 8
  '';

  resticCliWrapper = pkgs.writeShellScriptBin "restic-${cfg.name}" ''
    set -euo pipefail
    set -a
    # shellcheck disable=SC1091
    source ${lib.escapeShellArg config.sops.templates."restic-r2.env".path}
    set +a
    export RESTIC_REPOSITORY=${lib.escapeShellArg resticRepository}
    export RESTIC_PASSWORD_FILE=${lib.escapeShellArg config.sops.secrets.restic_repository_password.path}
    export RESTIC_CACHE_DIR=${lib.escapeShellArg resticCacheDir}
    exec ${lib.getExe pkgs.restic} "$@"
  '';

  tarArgs =
    lib.concatMapStringsSep " " (e: "--exclude=${lib.escapeShellArg e}") cfg.monthly.excludes
    + " "
    + lib.concatMapStringsSep " " lib.escapeShellArg cfg.monthly.paths;

  monthlyArchiveScript = pkgs.writeShellScript "monthly-backup-${cfg.name}" ''
    set -euo pipefail
    month="$(TZ=Asia/Tokyo ${pkgs.coreutils}/bin/date +%Y-%m)"
    timestamp="$(${pkgs.coreutils}/bin/date --utc +%Y%m%dT%H%M%SZ)"
    recipient=${lib.escapeShellArg ageRecipient}
    if [[ -z $recipient ]]; then
      echo "Missing age recipient for ${guestName}" >&2
      exit 1
    fi
    archive="$(${pkgs.coreutils}/bin/mktemp /tmp/monthly-backup.XXXXXX.tar.zst.age)"
    cleanup() {
      ${pkgs.coreutils}/bin/rm -f "$archive"
    }
    trap cleanup EXIT

    ${lib.optionalString (runUnderLock != null) "${runUnderLock} "}${pkgs.gnutar}/bin/tar \
      --create --file=- --directory=${lib.escapeShellArg cfg.monthly.directory} \
      --numeric-owner --acls --xattrs --sparse \
      ${tarArgs} \
      | ${pkgs.zstd}/bin/zstd --quiet --threads=1 --stdout \
      | ${lib.getExe pkgs.age} --encrypt --recipient "$recipient" \
      > "$archive"

    sha256="$(${pkgs.coreutils}/bin/sha256sum "$archive" | ${pkgs.coreutils}/bin/cut -d' ' -f1)"
    url="${r2Endpoint}/${cfg.name}/archive/$month/$timestamp.tar.zst.age"

    # Pass credentials via stdin config so the secret access key stays out of
    # /proc/cmdline and execve audit logs.
    printf 'user = "%s:%s"\n' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" \
      | ${lib.getExe pkgs.curl} \
          --fail-with-body --silent --show-error \
          --retry 3 --connect-timeout 30 --max-time 180 \
          --aws-sigv4 "aws:amz:auto:s3" \
          --header "x-amz-content-sha256: $sha256" \
          --upload-file "$archive" \
          --config - \
          "$url"
  '';

  mkBackupService =
    {
      description,
      execStart,
      environment ? { },
      extraServiceConfig ? { },
    }:
    {
      inherit description environment;
      wants = [ "network-online.target" ] ++ cfg.extraUnitDeps;
      after = [ "network-online.target" ] ++ cfg.extraUnitDeps;
      unitConfig.OnFailure = "backup-failure-notify@%n.service";
      serviceConfig =
        systemdHardening.backup
        // {
          Type = "oneshot";
          EnvironmentFile = config.sops.templates."restic-r2.env".path;
          ExecStart = execStart;
        }
        // lib.optionalAttrs (cfg.lock.mode == "stop-service") {
          ReadWritePaths = [ lockDir ];
        }
        // extraServiceConfig;
    }
    // lib.optionalAttrs (cfg.prepareCommand != null) {
      preStart = cfg.prepareCommand;
    };

  mkBackupTimer = schedule: {
    wantedBy = [ "timers.target" ];
    timerConfig = maintenanceSchedule.mkTimerConfig {
      inherit (schedule) calendar delay;
      persistent = true;
    };
  };
in
{
  options.infra.guest.backup = {
    enable = lib.mkEnableOption "Restic daily and encrypted monthly R2 backups";

    name = lib.mkOption {
      type = lib.types.str;
      default = guestName;
      description = "Logical service name used for unit names, lock file, and R2 bucket.";
    };

    displayName = lib.mkOption {
      type = lib.types.str;
      description = "Human-readable name used in descriptions and failure notifications.";
    };

    resticSubpath = lib.mkOption {
      type = lib.types.str;
      default = "restic";
      description = "Subpath inside the R2 bucket for the Restic repository.";
    };

    lock = {
      mode = lib.mkOption {
        type = lib.types.enum [
          "none"
          "stop-service"
          "shared-file"
        ];
        default = "none";
        description = "Locking strategy used around live backup reads.";
      };

      unit = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Systemd unit stopped under flock when lock.mode is stop-service.";
      };

      path = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Existing lock file acquired with shared flock when lock.mode is shared-file.";
      };

      timeout = lib.mkOption {
        type = lib.types.int;
        default = 60;
        description = "Timeout in seconds for shared-file flock acquisition.";
      };
    };

    extraUnitDeps = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Additional units added to wants/after for both backup services.";
    };

    prepareCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional command run before both daily Restic and monthly archive backups.";
    };

    daily = {
      paths = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "Paths backed up by Restic.";
      };

      exclude = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Exclude patterns passed to Restic.";
      };

      calendar = lib.mkOption {
        type = lib.types.str;
        description = "Systemd OnCalendar for the daily Restic backup.";
      };

      delay = lib.mkOption {
        type = lib.types.str;
        description = "Systemd RandomizedDelaySec for the daily Restic backup.";
      };
    };

    monthly = {
      directory = lib.mkOption {
        type = lib.types.str;
        default = "/";
        description = "Working directory passed to tar --directory.";
      };

      paths = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        description = "Relative paths (under monthly.directory) archived monthly.";
      };

      excludes = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Exclude patterns passed to tar.";
      };

      calendar = lib.mkOption {
        type = lib.types.str;
        description = "Systemd OnCalendar for the monthly encrypted archive.";
      };

      delay = lib.mkOption {
        type = lib.types.str;
        description = "Systemd RandomizedDelaySec for the monthly encrypted archive.";
      };
    };
  };

  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.enable == (topology.guests.${guestName}.monthly_archive or false);
          message = "Guest ${guestName}: infra.guest.backup.enable (${lib.boolToString cfg.enable}) must match topology.json monthly_archive.";
        }
      ]
      ++ lib.optionals cfg.enable [
        {
          assertion = cfg.lock.mode != "stop-service" || cfg.lock.unit != null;
          message = "infra.guest.backup.lock.unit must be set when lock.mode is stop-service.";
        }
        {
          assertion = cfg.lock.mode != "shared-file" || cfg.lock.path != null;
          message = "infra.guest.backup.lock.path must be set when lock.mode is shared-file.";
        }
      ];
    }
    (lib.mkIf cfg.enable {
      environment.systemPackages = [ resticCliWrapper ];

      sops = {
        secrets = {
          ntfy_topic = { };
          r2_access_key_id = { };
          r2_secret_access_key = { };
          restic_repository_password = { };
        };
        templates."restic-r2.env" = {
          content = ''
            AWS_ACCESS_KEY_ID=${config.sops.placeholder.r2_access_key_id}
            AWS_SECRET_ACCESS_KEY=${config.sops.placeholder.r2_secret_access_key}
            AWS_DEFAULT_REGION=auto
          '';
          owner = "root";
          group = "root";
          mode = "0400";
        };
      };

      systemd.tmpfiles.rules = lib.optional (
        cfg.lock.mode == "stop-service"
      ) "d ${lockDir} 0700 root root -";

      systemd.services = {
        "backup-failure-notify@".serviceConfig = systemdHardening.notification // {
          Type = "oneshot";
          LoadCredential = [ "ntfy-topic:${config.sops.secrets.ntfy_topic.path}" ];
          ExecStart = "${pkgs.infra.notify-ntfy}/bin/notify-ntfy --topic-file %d/ntfy-topic -- \"${cfg.displayName} backup failed\"";
        };

        "${cfg.name}-daily-backup" = mkBackupService {
          description = "Create a daily Restic ${cfg.displayName} backup";
          execStart = dailyBackupScript;
          environment = {
            RESTIC_REPOSITORY = resticRepository;
            RESTIC_PASSWORD_FILE = config.sops.secrets.restic_repository_password.path;
            RESTIC_CACHE_DIR = resticCacheDir;
          };
          extraServiceConfig = {
            CacheDirectory = resticCacheName;
            CacheDirectoryMode = "0700";
          };
        };

        "${cfg.name}-monthly-backup" = mkBackupService {
          description = "Create an encrypted monthly ${cfg.displayName} backup";
          execStart = monthlyArchiveScript;
        };
      };

      systemd.timers = {
        "${cfg.name}-daily-backup" = mkBackupTimer cfg.daily;
        "${cfg.name}-monthly-backup" = mkBackupTimer cfg.monthly;
      };
    })
  ];
}
