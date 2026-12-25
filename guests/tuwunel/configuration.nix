{
  config,
  lib,
  pkgs,
  ...
}:

let
  topology = import ../../modules/topology.nix;
  maintenanceSchedule = import ../../modules/maintenance-schedule.nix;
  systemdHardening = import ../../modules/systemd-hardening.nix;
  registrationToken = "/var/lib/tuwunel/registration-token";
  backupDirectory = "/var/lib/tuwunel-backups";
  livekitUrl = "wss://rtc.matrix.odarah.org";
  livekitApiKey = "tuwunel";
  tuwunelLocalPort = 8008;
  tuwunelLocalAddr = "127.0.0.1:${toString tuwunelLocalPort}";
  botHardening = systemdHardening.service // {
    RestrictAddressFamilies = [ "AF_INET" ];
  };
  tuwunelAdminService = {
    requires = [ "tuwunel.service" ];
    after = [ "tuwunel.service" ];
    unitConfig.ConditionPathExists = config.sops.secrets.tuwunel_admin_access_token.path;
    environment.TUWUNEL_ADMIN_API_ADDR = tuwunelLocalAddr;
    serviceConfig = systemdHardening.service // {
      User = "tuwunel-admin";
      Group = "tuwunel-admin";
      LoadCredential = [
        "tuwunel-admin-token:${config.sops.secrets.tuwunel_admin_access_token.path}"
      ];
      RestrictAddressFamilies = [ "AF_INET" ];
    };
  };
in
{
  infra.guest.egressPolicy.users = {
    meetd = {
      services = [ "meetd" ];
      mode = "custom";
      extraRules = [
        "ip daddr ${topology.guestAddress "rtc"} tcp dport 7880 counter accept"
        "ip daddr ${topology.guestAddress "nginx"} tcp sport 8081 ct direction reply counter accept"
      ];
    };
    matrix-bot = {
      services = [ "matrix-bot" ];
      mode = "custom";
      extraRules = [
        "ip daddr 127.0.0.1 tcp dport ${toString tuwunelLocalPort} counter accept"
      ];
    };
    tuwunel-admin = {
      services = [
        "tuwunel-admin-invite@"
        "tuwunel-local-media-prune"
      ];
      mode = "custom";
      extraRules = [
        "ip daddr 127.0.0.1 tcp dport ${toString tuwunelLocalPort} counter accept"
      ];
    };
    tuwunel = {
      services = [ "tuwunel" ];
      mode = "public-ip";
      extraRules = [
        "ip daddr ${topology.guestAddress "nginx"} tcp dport 443 counter accept"
      ];
    };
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

  users.groups.meetd = { };
  users.users.meetd = {
    isSystemUser = true;
    group = "meetd";
    home = "/var/lib/meetd";
  };

  users.groups.tuwunel-admin = { };
  users.users.tuwunel-admin = {
    isSystemUser = true;
    group = "tuwunel-admin";
  };

  services.matrix-tuwunel = {
    enable = true;
    environmentFile = config.sops.templates."tuwunel-livekit.env".path;
    settings.global = {
      server_name = "matrix.odarah.org";
      address = [
        "127.0.0.1"
        (topology.guestAddress "tuwunel")
      ];
      port = [ 8008 ];
      ip_source = "rightmost_x_forwarded_for";
      # Prefer A; only try AAAA if no A address is found.
      ip_lookup_strategy = 5;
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
      authentication.oidc.approved_redirect_hosts = [
        "element.matrix.odarah.org"
        "sable.matrix.odarah.org"
      ];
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
      turn_secret_file = "/run/credentials/tuwunel.service/turn-secret";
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
        remote_publish_servers = [ ];
      };
      error_on_unknown_config_opts = true;
    };
  };

  # The module creates /var/lib/tuwunel before start and runs this as its user.
  systemd.services.tuwunel = {
    serviceConfig =
      systemdHardening.override lib {
        SystemCallFilter = systemdHardening.service.SystemCallFilter ++ [
          # RocksDB background threads probe ioprio_set/setpriority and fall back on EPERM.
          "~@resources:EPERM"
          # tuwunel's core_affinity panics if sched_setaffinity returns EPERM.
          "sched_setaffinity"
        ];
      }
      // {
        StateDirectory = [ "tuwunel-backups" ];
        LoadCredential = [
          "turn-secret:${config.sops.secrets.turn_external_secret.path}"
        ];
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
    serviceConfig = systemdHardening.oneshot // {
      TimeoutStartSec = "10m";
      ExecStart = "${pkgs.systemd}/bin/systemctl kill --kill-whom=main --signal=SIGUSR2 tuwunel.service";
      PrivateNetwork = true;
      RestrictAddressFamilies = [ "AF_UNIX" ];
    };
  };

  systemd.timers.tuwunel-online-backup = {
    wantedBy = [ "timers.target" ];
    timerConfig = maintenanceSchedule.mkTimerConfig (
      maintenanceSchedule.daily.tuwunelOnlineBackup // { persistent = true; }
    );
  };

  systemd.services.tuwunel-local-media-prune = tuwunelAdminService // {
    description = "Prune expired local Tuwunel media, retaining current avatars";
    serviceConfig = tuwunelAdminService.serviceConfig // {
      Type = "oneshot";
      TimeoutStartSec = "10m";
      ExecStart = "${pkgs.infra.matrix-bot}/bin/tuwunel-admin prune-media";
    };
  };

  systemd.timers.tuwunel-local-media-prune = {
    description = "Daily local Tuwunel media expiry after seven days";
    wantedBy = [ "timers.target" ];
    timerConfig = maintenanceSchedule.mkTimerConfig (
      maintenanceSchedule.daily.tuwunelMediaPrune // { persistent = true; }
    );
  };

  sops = {
    secrets = {
      turn_external_secret = {
        restartUnits = [ "tuwunel.service" ];
      };
      matrix_bot_device_id = {
        restartUnits = [ "matrix-bot.service" ];
      };
      matrix_bot_access_token = {
        restartUnits = [ "matrix-bot.service" ];
      };
      matrix_bot_control_room_id = {
        restartUnits = [ "matrix-bot.service" ];
      };
      tuwunel_admin_access_token = { };
      livekit_api_secret = {
        restartUnits = [ "meetd.service" ];
      };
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
    };
  };

  infra.guest.backup = {
    enable = true;
    displayName = "Tuwunel";
    lock = {
      mode = "stop-service";
      unit = "matrix-bot.service";
    };
    # /var/lib/meetd holds only ephemeral call metadata (max 12h TTL) and is excluded intentionally.
    daily = {
      paths = [
        backupDirectory
        "/var/lib/tuwunel/media"
        registrationToken
        "/var/lib/matrix-bot"
      ];
      inherit (maintenanceSchedule.daily.matrixBotBackup) calendar delay;
    };
    monthly = {
      paths = [
        "var/lib/tuwunel-backups"
        "var/lib/tuwunel/registration-token"
        "var/lib/matrix-bot"
      ];
      inherit (maintenanceSchedule.monthly.tuwunelBackup) calendar delay;
    };
  };

  systemd.sockets.tuwunel-admin-invite = {
    description = "Socket for privilege-separated Tuwunel registration token helper";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = "/run/tuwunel-admin/invite.sock";
      Accept = true;
      PollLimitIntervalSec = "10min";
      PollLimitBurst = 5;
      SocketUser = "matrix-bot";
      SocketGroup = "matrix-bot";
      SocketMode = "0600";
    };
  };

  systemd.services."tuwunel-admin-invite@" = tuwunelAdminService // {
    description = "Privilege-separated Tuwunel registration token helper";
    serviceConfig = tuwunelAdminService.serviceConfig // {
      StandardInput = "socket";
      StandardOutput = "socket";
      StandardError = "journal";
      RuntimeMaxSec = "15s";
      ExecStart = "${pkgs.infra.matrix-bot}/bin/tuwunel-admin serve-invite";
    };
  };

  systemd.sockets.meetd-control = {
    description = "Control socket for meetd";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = "/run/meetd/control.sock";
      SocketUser = "matrix-bot";
      SocketGroup = "matrix-bot";
      SocketMode = "0600";
      Service = "meetd.service";
    };
  };

  systemd.services.meetd = {
    description = "LiveKit Meet call room manager and HTTP token API";
    wantedBy = [ "multi-user.target" ];
    requires = [ "meetd-control.socket" ];
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "meetd-control.socket"
    ];
    unitConfig.ConditionPathExists = config.sops.secrets.livekit_api_secret.path;
    environment = {
      MEET_LISTEN_ADDR = "${topology.guestAddress "tuwunel"}:8081";
      LIVEKIT_API_ADDR = "${topology.guestAddress "rtc"}:7880";
      LIVEKIT_WS_URL = livekitUrl;
      LIVEKIT_API_KEY = livekitApiKey;
    };

    serviceConfig = botHardening // {
      User = "meetd";
      Group = "meetd";
      StateDirectory = "meetd";
      StateDirectoryMode = "0700";
      LoadCredential = [
        "livekit-api-secret:${config.sops.secrets.livekit_api_secret.path}"
      ];
      ExecStart = "${pkgs.infra.matrix-bot}/bin/meetd";
      Restart = "on-failure";
      RestartSec = "10s";
    };
  };

  systemd.services.matrix-bot = {
    description = "Encrypted Matrix access and call bot";
    wantedBy = [ "multi-user.target" ];
    partOf = [ "tuwunel.service" ];
    # Requires= would cancel the bot's start instead of letting Restart=on-failure retry;
    # Landlock cannot add socket dirs after confinement, so missing dirs fail fast and retry.
    wants = [
      "tuwunel.service"
      "network-online.target"
      "tuwunel-admin-invite.socket"
      "meetd-control.socket"
    ];
    after = [
      "network-online.target"
      "tuwunel.service"
      "tuwunel-admin-invite.socket"
      "meetd-control.socket"
    ];
    unitConfig.ConditionPathExists = [
      config.sops.secrets.matrix_bot_access_token.path
      config.sops.secrets.matrix_bot_device_id.path
      config.sops.secrets.matrix_bot_control_room_id.path
    ];
    environment = {
      MATRIX_HOMESERVER_ADDR = tuwunelLocalAddr;
      INVITE_HELPER_SOCKET = "/run/tuwunel-admin/invite.sock";
      MEETD_CONTROL_SOCKET = "/run/meetd/control.sock";
    };

    serviceConfig = botHardening // {
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_UNIX"
      ];
      User = "matrix-bot";
      Group = "matrix-bot";
      StateDirectory = "matrix-bot";
      StateDirectoryMode = "0700";
      LoadCredential = [
        "matrix-bot-access-token:${config.sops.secrets.matrix_bot_access_token.path}"
        "matrix-bot-device-id:${config.sops.secrets.matrix_bot_device_id.path}"
        "matrix-bot-control-room-id:${config.sops.secrets.matrix_bot_control_room_id.path}"
      ];
      ExecStart = lib.getExe pkgs.infra.matrix-bot;
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };
}
