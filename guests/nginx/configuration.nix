{
  config,
  lib,
  pkgs,
  ...
}:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
  topology = import ../../modules/topology.nix;
  systemdHardening = (import ../../modules/systemd-hardening.nix).service;
  odarahHost = "odarah.org";
  matrixHost = "matrix.odarah.org";
  cinnyHost = "cinny.matrix.odarah.org";
  elementHost = "element.matrix.odarah.org";
  meetHost = "meet.odarah.org";
  rtcHost = "rtc.matrix.odarah.org";
  sableHost = "sable.matrix.odarah.org";
  pushHost = "push.matrix.odarah.org";
  davHost = "dav.odarah.org";
  prosodyAddress = topology.guestAddress "prosody";
  tuwunelAddress = topology.guestAddress "tuwunel";
  rtcAddress = topology.guestAddress "rtc";
  sygnalAddress = topology.guestAddress "sygnal";
  radicaleAddress = topology.guestAddress "radicale";
  oidcRoot = pkgs.linkFarm "oidc-root" [
    {
      name = "tuwunel-oidc.css";
      path = ./tuwunel-oidc.css;
    }
  ];
  matrixLandingRoot = pkgs.linkFarm "matrix-landing-root" [
    {
      name = "index.html";
      path = ./matrix-landing.html;
    }
  ];
  odarahLandingRoot = pkgs.linkFarm "odarah-landing-root" [
    {
      name = "index.html";
      path = ./odarah-landing.html;
    }
  ];

  webClients = import ./web-clients.nix {
    inherit
      pkgs
      matrixHost
      rtcHost
      pushHost
      ;
    sable-unwrapped = pkgs.infra.sable-unwrapped;
  };

  caddyPackage = pkgs.caddy.withPlugins {
    plugins = [ "github.com/mholt/caddy-ratelimit@v0.1.0" ];
    hash = "sha256-Vup9N2cWtd3pznLRdFpzOnwHZ8QvbyKRfYl7t2b8EnM=";
  };

  caddyConfig = pkgs.runCommand "nginx-Caddyfile" { } ''
    substitute ${./Caddyfile} "$out" \
      --subst-var-by ODARAH_LANDING_ROOT ${lib.escapeShellArg (toString odarahLandingRoot)} \
      --subst-var-by MATRIX_LANDING_ROOT ${lib.escapeShellArg (toString matrixLandingRoot)} \
      --subst-var-by MEET_ROOT ${lib.escapeShellArg (toString webClients.meet)} \
      --subst-var-by CINNY_ROOT ${lib.escapeShellArg (toString webClients.cinny)} \
      --subst-var-by ELEMENT_ROOT ${lib.escapeShellArg (toString webClients.element)} \
      --subst-var-by SABLE_ROOT ${lib.escapeShellArg (toString webClients.sable)} \
      --subst-var-by OIDC_ROOT ${lib.escapeShellArg (toString oidcRoot)} \
      --subst-var-by LANDING_CSP "$(<${webClients.cspPolicies}/landing.csp)" \
      --subst-var-by SABLE_CSP "$(<${webClients.cspPolicies}/sable.csp)" \
      --subst-var-by CINNY_CSP "$(<${webClients.cspPolicies}/cinny.csp)" \
      --subst-var-by CINNY_CALL_CSP "$(<${webClients.cspPolicies}/cinny-call.csp)" \
      --subst-var-by ELEMENT_CSP "$(<${webClients.cspPolicies}/element.csp)" \
      --subst-var-by ELEMENT_EMBEDDED_CALL_CSP "$(<${webClients.cspPolicies}/element-embedded-call.csp)" \
      --subst-var-by MEET_CSP "$(<${webClients.cspPolicies}/meet.csp)" \
      --subst-var-by TUWUNEL_ADDRESS ${lib.escapeShellArg tuwunelAddress} \
      --subst-var-by RTC_ADDRESS ${lib.escapeShellArg rtcAddress} \
      --subst-var-by SYGNAL_ADDRESS ${lib.escapeShellArg sygnalAddress} \
      --subst-var-by RADICALE_ADDRESS ${lib.escapeShellArg radicaleAddress}
  '';
  caddyRuntimeConfig =
    pkgs.runCommand "caddy-runtime.json" { nativeBuildInputs = [ caddyPackage ]; }
      ''
        caddy adapt --config ${caddyConfig} --adapter caddyfile > "$out"
      '';
in
{
  # Keep these build targets available for the update script and local inspection.
  system.build = {
    inherit (webClients) sable;
    inherit caddyConfig caddyRuntimeConfig;
  };

  infra.guest.acme = {
    enable = true;
    inherit (certificates.profiles.nginx) domain extraDomainNames;
    group = "caddy";
    reloadServices = [ "caddy.service" ];
    serviceLabel = "nginx";
  };

  networking.nftables = {
    enable = true;
    tables.nginx-egress = {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority filter; policy accept;
          ip daddr 127.0.0.1 tcp dport 8447 meta skuid != "${config.services.nginx.user}" counter reject
          meta skuid "${config.services.nginx.user}" jump nginx_egress
          meta skuid "caddy" jump caddy_egress
        }

        chain nginx_egress {
          # Preserve responses to TCP stream clients without granting arbitrary
          # established outbound connections to the Nginx worker UID.
          ct direction reply counter accept
          ip daddr 127.0.0.1 tcp dport { 8447, 9444, 9445, 9446 } counter accept
          ip daddr ${prosodyAddress} tcp dport 443 counter accept
          ip daddr ${rtcAddress} tcp dport 5349 counter accept
          counter reject with icmpx type admin-prohibited
        }

        chain caddy_egress {
          ct direction reply counter accept
          ip daddr ${tuwunelAddress} tcp dport { 8008, 8081 } counter accept
          ip daddr ${rtcAddress} tcp dport 7880 counter accept
          ip daddr ${sygnalAddress} tcp dport 5000 counter accept
          ip daddr ${radicaleAddress} tcp dport 5232 counter accept
          counter reject with icmpx type admin-prohibited
        }
      '';
    };
    # Rewrite only the build-check copy, not the installed username rules.
    preCheckRuleset = ''
      substituteInPlace ruleset.conf \
        --replace-fail 'meta skuid != "${config.services.nginx.user}"' 'meta skuid != 65534' \
        --replace-fail 'meta skuid "${config.services.nginx.user}"' 'meta skuid 65534' \
        --replace-fail 'meta skuid "caddy"' 'meta skuid 65534'
    '';
  };

  systemd.services.nginx = {
    bindsTo = [ "nftables.service" ];
    after = [ "nftables.service" ];
    serviceConfig = {
      AmbientCapabilities = lib.mkForce [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = lib.mkForce [ "CAP_NET_BIND_SERVICE" ];
      LimitNOFILE = 16384;
      MemoryDenyWriteExecute = lib.mkForce true;
      # pkgs.nginx is built with --with-file-aio and calls io_setup/io_destroy
      # on worker lifecycle; allow only those so io_uring_* stays blocked.
      SystemCallFilter = lib.mkForce (
        systemdHardening.SystemCallFilter
        ++ [
          "io_setup"
          "io_destroy"
          "~@resources"
        ]
      );
      InaccessiblePaths = [
        "-/var/lib/acme"
        "-/run/secrets"
        "-/run/caddy"
        "-/var/log/caddy"
      ];
    };
  };

  services.caddy = {
    enable = true;
    package = caddyPackage;
    configFile = caddyRuntimeConfig;
    adapter = null;
    enableReload = true;
  };

  systemd.services.caddy = {
    bindsTo = [ "nftables.service" ];
    requires = [ "acme-${matrixHost}.service" ];
    after = [
      "nftables.service"
      "acme-${matrixHost}.service"
      "nginx.service"
    ];
    serviceConfig = {
      RuntimeDirectory = "caddy";
      RuntimeDirectoryMode = "0700";
      LogsDirectoryMode = "0750";
      UMask = "0027";
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      ProtectSystem = "strict";
      ProtectProc = "invisible";
      PrivateTmp = true;
      PrivateIPC = true;
      PrivateMounts = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      LockPersonality = true;
      MemoryDenyWriteExecute = true;
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      # The admin API uses a Unix socket; HTTP listeners and proxies need IP sockets.
      RestrictAddressFamilies = [
        "AF_UNIX"
        "AF_INET"
        "AF_INET6"
      ];
      SystemCallArchitectures = "native";
      SystemCallErrorNumber = "EPERM";
      SystemCallFilter = [
        "@system-service"
        # Keep @chown: Caddy's file logger can preserve ownership on rotation.
        "~@aio @debug @ipc @keyring @mount @setuid capset name_to_handle_at userfaultfd"
      ];
      # Leave the ACME certificate readable.
      InaccessiblePaths = [
        "-/run/secrets"
        "-/run/secrets.d"
        "-/run/nginx"
        "-/var/cache/nginx"
        "-/var/lib/nginx"
        "-/var/log/nginx"
      ];
    };
  };

  services.nginx = {
    enable = true;
    # The guest has one CPU of quota; extra workers do not add CPU capacity.
    workerProcesses = 1;
    # TLS passes through one stream proxy before Caddy's HTTP listener, so
    # internal connections consume worker slots during scan bursts.
    eventsConfig = ''
      worker_connections 4096;
    '';
    # Forward ciphertext; only Caddy and the XMPP/TURN backends terminate TLS.
    # The intermediate listeners strip PROXY protocol for XMPP/TURN.
    streamConfig = ''
      set_real_ip_from 127.0.0.1;

      map $ssl_preread_server_name $tls_dispatch {
        ${odarahHost} 127.0.0.1:8447;
        ${matrixHost} 127.0.0.1:8447;
        ${cinnyHost} 127.0.0.1:8447;
        ${elementHost} 127.0.0.1:8447;
        ${meetHost} 127.0.0.1:8447;
        ${rtcHost} 127.0.0.1:8447;
        ${sableHost} 127.0.0.1:8447;
        ${pushHost} 127.0.0.1:8447;
        ${davHost} 127.0.0.1:8447;
        turn.odarah.org 127.0.0.1:9446;
        xmpp.odarah.org 127.0.0.1:9444;
        conference.xmpp.odarah.org 127.0.0.1:9444;
        share.xmpp.odarah.org 127.0.0.1:9444;
        default 127.0.0.1:9445;
      }

      server {
        listen 0.0.0.0:443;
        ssl_preread on;
        proxy_protocol on;
        proxy_pass $tls_dispatch;
      }

      server {
        listen 127.0.0.1:9444 proxy_protocol;
        proxy_pass ${prosodyAddress}:443;
      }

      server {
        listen 127.0.0.1:9445 proxy_protocol;
        return "";
      }

      server {
        listen 127.0.0.1:9446 proxy_protocol;
        proxy_pass ${rtcAddress}:5349;
      }
    '';
  };
}
