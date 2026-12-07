{
  config,
  configurationName,
  lib,
  pkgs,
  ...
}:

let
  maintenanceSchedule = import ../../modules/maintenance-schedule.nix;
  oneshotHardening = import ../../modules/guest/oneshot-hardening.nix;
  matrixBot = pkgs.callPackage ../../packages/matrix-bot/package.nix { };
  registrationToken = "/var/lib/tuwunel/registration-token";
  backupDirectory = "/var/lib/tuwunel-backups";
  livekitUrl = "wss://rtc.matrix.odarah.org";
  livekitApiKey = "tuwunel";
  backupFailureNotifier = pkgs.writeShellScript "notify-backup-failure" ''
    topic="$(<"$CREDENTIALS_DIRECTORY/ntfy-topic")"
    ${pkgs.curl}/bin/curl \
      --silent \
      --show-error \
      --fail \
      --output /dev/null \
      --max-time 15 \
      --header "Priority: 5" \
      --header "Tags: warning" \
      --data-binary "Tuwunel backup failed" \
      "https://ntfy.sh/$topic"
  '';
in
{
  networking.hostName = configurationName;
  networking.useDHCP = true;
  networking.firewall.enable = false;

  networking.nftables = {
    enable = true;
    flushRuleset = false;
    tables.matrix-bot-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;

          meta skuid "matrix-bot" ip daddr 127.0.0.1 tcp dport 8008 counter accept
          meta skuid "matrix-bot" ip daddr 10.77.3.15 tcp dport 7880 counter accept
          meta skuid "matrix-bot" ip daddr 10.77.3.13 tcp sport 8081 ct direction reply counter accept
          meta skuid "matrix-bot" counter reject with icmpx type admin-prohibited
        }
      '';
    };
    # The build sandbox has no matrix-bot user. Only nft --check's copy is
    # rewritten; the installed rules resolve the existing guest user by name.
    preCheckRuleset = ''
      substituteInPlace ruleset.conf \
        --replace-fail 'meta skuid "matrix-bot"' 'meta skuid 65534'
    '';
  };

  environment.systemPackages = [
    pkgs.curl
    pkgs.jq
  ];

  users.groups.matrix-bot = { };
  users.users.matrix-bot = {
    isSystemUser = true;
    group = "matrix-bot";
    home = "/var/lib/matrix-bot";
  };

  services.matrix-tuwunel = {
    enable = true;
    environmentFile = config.sops.templates."tuwunel-livekit.env".path;
    settings.global = {
      server_name = "matrix.odarah.org";
      address = [
        "127.0.0.1"
        "10.77.3.14"
      ];
      port = [ 8008 ];
      ip_source = "rightmost_x_forwarded_for";
      ip_lookup_strategy = 1;
      max_request_size = 1024 * 1024 * 1024;
      max_response_size = 128 * 1024 * 1024;
      media.url_preview = {
        domain_explicit_allowlist = [
          # 動画
          "youtube.com"
          "youtu.be"
          "nicovideo.jp"
          "nico.ms"

          # 開発・技術
          "github.com"
          "gitlab.com"
          "qiita.com"
          "zenn.dev"
          "stackoverflow.com"

          # 開発者コミュニティ
          "dev.to"
          "ycombinator.com"
          "serverfault.com"
          "superuser.com"
          "codeberg.org"
          "stackexchange.com"
          "unix.stackexchange.com"
          "security.stackexchange.com"
          "networkengineering.stackexchange.com"
          "cs.stackexchange.com"
          "crypto.stackexchange.com"

          # パッケージ・ライブラリ
          "npmjs.com"
          "pypi.org"
          "crates.io"
          "docs.rs"
          "go.dev"
          "docker.com"

          # 公式ドキュメント・技術ブログ
          "mozilla.org"
          "cloudflare.com"
          "web.dev"
          "chrome.com"
          "microsoft.com"
          "archlinux.org"

          # その他
          "arxiv.org"

          # 記事・情報
          "note.com"
          "wikipedia.org"

          # SNS
          "x.com"
          "twitter.com"
          "bsky.app"
          "reddit.com"

          # 画像
          "imgur.com"
          "gyazo.com"
        ];
        # Also admit hosts with one extra label, including meta.<category>.stackexchange.com.
        check_root_domain = true;
        max_spider_size = "768 KiB";
        max_media_size = "10 MiB";
        cache_ttl = 86400;
      };
      new_user_displayname_suffix = "";
      allow_registration = true;
      registration_token_file = registrationToken;
      oidc_native_auth = true;
      oidc_require_pkce = true;
      oidc_require_device_scope = false;
      oidc_rc_per_second = 1;
      oidc_rc_burst_count = 20;
      oidc_registration_allowed_redirect_hosts = [ ];
      oidc_require_client_approval = true;
      refresh_token_ttl = 90 * 24 * 60 * 60;
      refresh_token_idle_only = true;
      refresh_token_hard_logout = false;
      login_token_ttl = 5 * 60 * 1000;
      allow_encryption = true;
      encryption_enabled_by_default_for_room_type = "invite";
      grant_admin_to_first_user = false;
      admin_escape_commands = false;
      federate_admin_room = false;
      allow_unlisted_room_search_by_id = false;
      delete_rooms_after_leave = true;
      require_auth_for_profile_requests = true;
      cache_capacity_modifier = 1.0;
      db_cache_capacity_mb = 256;
      db_write_buffer_capacity_mb = 52;
      rocksdb_allow_fallocate = false;
      database_backup_path = backupDirectory;
      database_backups_to_keep = 2;
      admin_signal_execute = [
        "server backup-database"
        "media delete-range 7d --older-than"
      ];
      turn_uris = [
        "turn:turn.odarah.org:3478?transport=udp"
        "turn:turn.odarah.org:3478?transport=tcp"
        "turns:turn.odarah.org:443?transport=tcp"
        "turns:turn.odarah.org:5349?transport=tcp"
      ];
      turn_ttl = 86400;
      turn_secret_file = config.sops.secrets.turn_external_secret.path;
      well_known.client = "https://matrix.odarah.org";
      well_known.rtc_transports = [
        # Needed for Element Call 0.28.1/0.28.2; 0.29+ uses the m.livekit transport
        # that Tuwunel advertises automatically from [global.livekit].
        {
          type = "livekit";
          url = livekitUrl;
        }
      ];
      livekit = {
        url = livekitUrl;
        api_key = livekitApiKey;
      };
      error_on_unknown_config_opts = true;
    };
  };

  # The module creates /var/lib/tuwunel before start and runs this as its user.
  systemd.services.tuwunel = {
    serviceConfig = {
      CapabilityBoundingSet = "";
      StateDirectory = [ "tuwunel-backups" ];
      ExecStartPre = pkgs.writeShellScript "tuwunel-registration-token" ''
        set -eu
        if ! test -s ${lib.escapeShellArg registrationToken}; then
          umask 077
          ${lib.getExe pkgs.openssl} rand -hex 32 > ${lib.escapeShellArg "${registrationToken}.new"}
          ${pkgs.coreutils}/bin/chmod 0600 ${lib.escapeShellArg "${registrationToken}.new"}
          ${pkgs.coreutils}/bin/mv ${lib.escapeShellArg "${registrationToken}.new"} ${lib.escapeShellArg registrationToken}
        fi
      '';
    };
  };

  systemd.services.tuwunel-online-backup = {
    description = "Trigger a Tuwunel online database backup";
    requires = [ "tuwunel.service" ];
    after = [ "tuwunel.service" ];
    unitConfig.OnFailure = "backup-failure-notify@%n.service";
    serviceConfig = oneshotHardening.base // {
      Type = "oneshot";
      TimeoutStartSec = "10m";
      ExecStart = "${pkgs.systemd}/bin/systemctl kill --kill-whom=main --signal=SIGUSR2 tuwunel.service";
      PrivateNetwork = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
    };
  };

  systemd.timers.tuwunel-online-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = maintenanceSchedule.daily.tuwunelOnlineBackup.calendar;
      Persistent = true;
      RandomizedDelaySec = maintenanceSchedule.daily.tuwunelOnlineBackup.delay;
      FixedRandomDelay = true;
      AccuracySec = "1s";
    };
  };

  systemd.services.tuwunel-local-media-prune = {
    description = "Prune expired local Tuwunel media, retaining current avatars";
    requires = [ "tuwunel.service" ];
    # Reuse the bot's identity and its existing restricted API egress rules.
    bindsTo = [ "nftables.service" ];
    after = [
      "tuwunel.service"
      "nftables.service"
    ];
    serviceConfig = oneshotHardening.base // {
      Type = "oneshot";
      User = "matrix-bot";
      Group = "matrix-bot";
      TimeoutStartSec = "10m";
      LoadCredential = [ "matrix-admin-token:${config.sops.secrets.matrix_bot_access_token.path}" ];
    };
    script = ''
      set -euo pipefail
      token="$(<"$CREDENTIALS_DIRECTORY/matrix-admin-token")"
      if [[ -z "$token" || "$token" == *$'\r'* || "$token" == *$'\n'* ]]; then
        echo "Invalid Matrix admin token credential" >&2
        exit 1
      fi

      now="$(${pkgs.coreutils}/bin/date +%s)"
      before_ts=$(( (now - 7 * 24 * 60 * 60) * 1000 ))
      # Keep credentials out of argv and the journal; never follow redirects.
      # Tuwunel compares storage mtime, not last access or message deletion time.
      printf 'Authorization: Bearer %s\n' "$token" \
        | ${pkgs.curl}/bin/curl \
          --disable --silent --show-error --fail \
          --connect-timeout 10 --max-time 540 \
          --noproxy '*' --proto '=http' \
          --request POST \
          --header @- \
          --header 'Content-Type: application/json' \
          --data '{}' \
          "http://127.0.0.1:8008/_synapse/admin/v1/media/delete?before_ts=$before_ts&keep_profiles=true" \
        | ${pkgs.jq}/bin/jq --exit-status --raw-output '
          if (.total | type == "number" and . >= 0 and . == floor) then
            "Deleted \(.total) expired local media items (current avatars retained)"
          else
            error("Invalid media pruning response")
          end
        '
    '';
  };

  systemd.timers.tuwunel-local-media-prune = {
    description = "Daily local Tuwunel media expiry after seven days";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = maintenanceSchedule.daily.tuwunelMediaPrune.calendar;
      Persistent = true;
      RandomizedDelaySec = maintenanceSchedule.daily.tuwunelMediaPrune.delay;
      FixedRandomDelay = true;
      AccuracySec = "1s";
    };
  };

  sops = {
    secrets = {
      turn_external_secret = {
        owner = "tuwunel";
        group = "tuwunel";
        mode = "0400";
        restartUnits = [ "tuwunel.service" ];
      };
      ntfy_topic = { };
      r2_access_key_id = { };
      r2_secret_access_key = { };
      restic_repository_password = { };
      matrix_bot_device_id = { };
      matrix_bot_access_token = { };
      livekit_api_secret = { };
    };

    templates = {
      "tuwunel-livekit.env" = {
        content = ''
          TUWUNEL_LIVEKIT__API_SECRET=${config.sops.placeholder.livekit_api_secret}
        '';
        owner = "root";
        group = "root";
        mode = "0400";
        restartUnits = [ "tuwunel.service" ];
      };
      "restic-r2.env" = {
        content = ''
          AWS_ACCESS_KEY_ID=${config.sops.placeholder.r2_access_key_id}
          AWS_SECRET_ACCESS_KEY=${config.sops.placeholder.r2_secret_access_key}
          AWS_DEFAULT_REGION=auto
        '';
        owner = "root";
        group = "root";
        mode = "0400";
      };

      "matrix-bot.env" = {
        content = ''
          MATRIX_USER_ID=@invite-bot:matrix.odarah.org
          MATRIX_DEVICE_ID=${config.sops.placeholder.matrix_bot_device_id}
          MATRIX_ACCESS_TOKEN=${config.sops.placeholder.matrix_bot_access_token}
          LIVEKIT_API_KEY=${livekitApiKey}
          LIVEKIT_API_SECRET=${config.sops.placeholder.livekit_api_secret}
          LIVEKIT_API_URL=http://10.77.3.15:7880
          LIVEKIT_WS_URL=${livekitUrl}
          MEET_LISTEN_ADDR=10.77.3.14:8081
        '';
        owner = "matrix-bot";
        group = "matrix-bot";
        mode = "0400";
        restartUnits = [ "matrix-bot.service" ];
      };
    };
  };

  services.restic.backups.tuwunel = {
    repository = "s3:https://6ecd930c8cd4dc63f87c9398762626e8.r2.cloudflarestorage.com/tuwunel/restic";
    paths = [
      backupDirectory
      "/var/lib/tuwunel/media"
      registrationToken
      "/var/lib/matrix-bot"
    ];
    environmentFile = config.sops.templates."restic-r2.env".path;
    passwordFile = config.sops.secrets.restic_repository_password.path;
    initialize = true;
    pruneOpts = [
      "--keep-daily 14"
      "--keep-weekly 8"
    ];
    backupPrepareCommand = ''
      ${pkgs.systemd}/bin/systemctl stop matrix-bot.service
    '';
    backupCleanupCommand = ''
      ${pkgs.systemd}/bin/systemctl start matrix-bot.service
    '';
    timerConfig = {
      OnCalendar = maintenanceSchedule.daily.matrixBotBackup.calendar;
      Persistent = true;
      RandomizedDelaySec = maintenanceSchedule.daily.matrixBotBackup.delay;
      FixedRandomDelay = true;
      AccuracySec = "1s";
    };
  };

  systemd.services."restic-backups-tuwunel".serviceConfig = oneshotHardening.backup;

  systemd.services."backup-failure-notify@".serviceConfig = oneshotHardening.notification // {
    Type = "oneshot";
    LoadCredential = [ "ntfy-topic:${config.sops.secrets.ntfy_topic.path}" ];
    ExecStart = backupFailureNotifier;
  };
  systemd.services."restic-backups-tuwunel".unitConfig.OnFailure = "backup-failure-notify@%n.service";
  systemd.services.tuwunel-monthly-backup = {
    description = "Create an encrypted monthly Tuwunel backup";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    unitConfig.OnFailure = "backup-failure-notify@%n.service";
    serviceConfig = oneshotHardening.backup // {
      Type = "oneshot";
      EnvironmentFile = config.sops.templates."restic-r2.env".path;
    };
    preStart = ''
      ${pkgs.systemd}/bin/systemctl stop matrix-bot.service
    '';
    script = ''
      set -o pipefail
      month="$(TZ=Asia/Tokyo ${pkgs.coreutils}/bin/date +%Y-%m)"
      timestamp="$(${pkgs.coreutils}/bin/date --utc +%Y%m%dT%H%M%SZ)"
      recipient="$(${pkgs.age}/bin/age-keygen -y ${config.sops.age.keyFile})"
      export RCLONE_CONFIG_R2_TYPE=s3
      export RCLONE_CONFIG_R2_PROVIDER=Cloudflare
      export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID"
      export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY"
      export RCLONE_CONFIG_R2_ENDPOINT=https://6ecd930c8cd4dc63f87c9398762626e8.r2.cloudflarestorage.com
      export RCLONE_CONFIG_R2_REGION=auto
      export RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true

      ${pkgs.gnutar}/bin/tar \
        --create --file=- --directory=/ --numeric-owner --acls --xattrs --sparse \
        var/lib/tuwunel-backups \
        var/lib/tuwunel/registration-token \
        var/lib/matrix-bot \
        | ${pkgs.zstd}/bin/zstd --quiet --threads=1 --stdout \
        | ${lib.getExe pkgs.age} --encrypt --recipient "$recipient" \
        | ${lib.getExe pkgs.rclone} --config /dev/null rcat \
          "r2:tuwunel/archive/$month/$timestamp.tar.zst.age"
    '';
    postStop = ''
      ${pkgs.systemd}/bin/systemctl start matrix-bot.service
    '';
  };

  systemd.timers.tuwunel-monthly-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = maintenanceSchedule.monthly.tuwunelBackup.calendar;
      Persistent = true;
      RandomizedDelaySec = maintenanceSchedule.monthly.tuwunelBackup.delay;
      FixedRandomDelay = true;
      AccuracySec = "1s";
    };
  };

  systemd.services.matrix-bot = {
    description = "Encrypted Matrix access and call bot";
    wantedBy = [ "multi-user.target" ];
    requires = [ "tuwunel.service" ];
    # Stop the bot before its egress rules are removed, and do not start it
    # unless nftables has successfully installed them.
    bindsTo = [ "nftables.service" ];
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "nftables.service"
      "tuwunel.service"
    ];
    unitConfig.ConditionPathExists = config.sops.templates."matrix-bot.env".path;

    serviceConfig = {
      User = "matrix-bot";
      Group = "matrix-bot";
      StateDirectory = "matrix-bot";
      StateDirectoryMode = "0700";
      EnvironmentFile = config.sops.templates."matrix-bot.env".path;
      ExecStart = lib.getExe matrixBot;
      Restart = "on-failure";
      RestartSec = "30s";
      UMask = "0077";

      # IPAddressAllow/Deny require cgroup BPF, which the host kernel disables.
      # The UID-scoped nftables rules above provide the egress restriction.
      CapabilityBoundingSet = "";
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      NoNewPrivileges = true;
      PrivateDevices = true;
      PrivateIPC = true;
      PrivateTmp = true;
      ProcSubset = "pid";
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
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
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      SystemCallFilter = [
        "@system-service"
        "~@privileged"
        "~@resources"
      ];
    };
  };

  system.stateVersion = "26.05";
}
