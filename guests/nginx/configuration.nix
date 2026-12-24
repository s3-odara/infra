{
  config,
  lib,
  options,
  pkgs,
  ...
}:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
  topology = import ../../modules/topology.nix;
  systemdHardening = import ../../modules/systemd-hardening.nix;
  matrixHost = "matrix.odarah.org";
  rtcHost = "rtc.matrix.odarah.org";
  nginxHosts = certificates.profileDomains "nginx";
  prosodyHosts = certificates.profileDomains "prosody";
  redirectHosts = lib.concatStringsSep " " (
    lib.subtractLists [ "push.${certificates.apex}" certificates.pushEndpointHost ] nginxHosts
    ++ prosodyHosts
  );
  pushAddress = topology.guestAddress "push";
  prosodyAddress = topology.guestAddress "prosody";
  tuwunelAddress = topology.guestAddress "tuwunel";
  rtcAddress = topology.guestAddress "rtc";
  davAddress = topology.guestAddress "dav";
  pushEndpointClients = [
    "push"
    "dav"
  ];
  pushClientIPv4s = map topology.guestAddress pushEndpointClients;
  pushClientIPv6s = map topology.guestAddressIPv6 pushEndpointClients;
  nginxWorkerConnections = 4096;
  # Give each stream worker >= 2x FDs (client + upstream) with headroom for
  # listener/log/control sockets.
  nginxNofileLimit = nginxWorkerConnections * 4;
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
    inherit pkgs matrixHost rtcHost;
    sable-unwrapped = pkgs.infra.sable-unwrapped;
  };

  caddyPackage = pkgs.caddy.withPlugins {
    plugins = [ "github.com/mholt/caddy-ratelimit@v0.1.0" ];
    hash = "sha256-Vup9N2cWtd3pznLRdFpzOnwHZ8QvbyKRfYl7t2b8EnM=";
  };

  caddyConfig = pkgs.runCommand "nginx-Caddyfile" { } ''
    substitute ${./Caddyfile} "$out" \
      --subst-var-by REDIRECT_HOSTS ${lib.escapeShellArg redirectHosts} \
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
      --subst-var-by TUWUNEL_ADDRESS_IPV6 ${lib.escapeShellArg (topology.guestAddressIPv6 "tuwunel")} \
      --subst-var-by RTC_ADDRESS ${lib.escapeShellArg rtcAddress} \
      --subst-var-by DAV_ADDRESS ${lib.escapeShellArg davAddress} \
      --subst-var-by PUSH_ADDRESS ${lib.escapeShellArg pushAddress} \
      --subst-var-by PUSH_ENDPOINT_HOST ${lib.escapeShellArg certificates.pushEndpointHost}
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
        chain push_endpoint_input {
          type filter hook input priority filter; policy accept;
          # Keep the shared address from opening other nginx ports to internal push clients.
          # Replies to Caddy's own connections to those backends are unaffected.
          ip saddr { ${lib.concatStringsSep ", " pushClientIPv4s} } ct direction original tcp dport 443 counter accept
          ip saddr { ${lib.concatStringsSep ", " pushClientIPv4s} } ct direction original meta l4proto { tcp, udp } counter drop
          ip6 saddr { ${lib.concatStringsSep ", " pushClientIPv6s} } ct direction original meta l4proto { tcp, udp } counter drop
        }
        chain output {
          type filter hook output priority filter; policy accept;
          # Only nginx may reach the Caddy listener that trusts PROXY protocol.
          ip daddr 127.0.0.1 tcp dport 8447 meta skuid != "${config.services.nginx.user}" counter reject
          meta skuid "${config.services.nginx.user}" jump nginx_egress
          meta skuid "caddy" jump caddy_egress
        }

        chain nginx_egress {
          # Preserve responses to TCP stream clients without granting arbitrary
          # established outbound connections to the Nginx worker UID.
          ct direction reply counter accept
          ip daddr 127.0.0.1 tcp dport 8447 counter accept
          ip daddr 127.0.0.1 tcp dport { 9444, 9445, 9446 } counter accept
          ip daddr ${prosodyAddress} tcp dport 443 counter accept
          ip daddr ${rtcAddress} tcp dport 5349 counter accept
          counter reject with icmpx type admin-prohibited
        }

        chain caddy_egress {
          ct direction reply counter accept
          ip daddr ${tuwunelAddress} tcp dport { 8008, 8081 } counter accept
          ip daddr ${rtcAddress} tcp dport 7880 counter accept
          ip daddr ${davAddress} tcp dport 4000 counter accept
          ip daddr ${pushAddress} tcp dport { 8080, 8082, 8083 } counter accept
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
    serviceConfig = systemdHardening.override lib {
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      LimitNOFILE = nginxNofileLimit;
      # pkgs.nginx is built with --with-file-aio and probes io_setup on worker
      # lifecycle; return EPERM so it falls back cleanly while keeping @aio blocked.
      SystemCallFilter = systemdHardening.service.SystemCallFilter ++ [ "~@aio:EPERM" ];
      InaccessiblePaths = systemdHardening.service.InaccessiblePaths ++ [
        "-/var/lib/acme"
        "-/run/secrets"
        "-/run/secrets.d"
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
    serviceConfig = systemdHardening.service // {
      RuntimeDirectory = "caddy";
      LogsDirectoryMode = "0750";
      UMask = "0027";
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      # Reset the base unit's AmbientCapabilities list before narrowing it.
      AmbientCapabilities = [
        ""
        "CAP_NET_BIND_SERVICE"
      ];
      # Keep @chown: Caddy's file logger can preserve ownership on rotation.
      SystemCallFilter = systemdHardening.service.SystemCallFilter ++ [ "@chown" ];
      # Leave the ACME certificate readable.
      InaccessiblePaths = systemdHardening.service.InaccessiblePaths ++ [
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
    # LimitNOFILE is enforced by systemd (~@resources blocks setrlimit),
    # so worker_rlimit_nofile is intentionally omitted from nginx.conf.
    checkConfig.skips = options.services.nginx.checkConfig.skips.default ++ [
      "worker_rlimit_nofile_vs_connections"
    ];
    # The guest has one CPU of quota; extra workers do not add CPU capacity.
    workerProcesses = 1;
    # TLS passes through one stream proxy before Caddy's HTTP listener, so
    # internal connections consume worker slots during scan bursts.
    eventsConfig = ''
      worker_connections ${toString nginxWorkerConnections};
    '';
    # Forward ciphertext; only Caddy and the XMPP/TURN backends terminate TLS.
    # The intermediate listeners strip PROXY protocol for XMPP/TURN.
    streamConfig = ''
      set_real_ip_from 127.0.0.1;

      map $ssl_preread_server_name $tls_dispatch {
        ${lib.concatMapStringsSep "\n        " (host: "${host} 127.0.0.1:8447;") nginxHosts}
        ${lib.concatMapStringsSep "\n        " (host: "${host} 127.0.0.1:9444;") prosodyHosts}
        turn.odarah.org 127.0.0.1:9446;
        default 127.0.0.1:9445;
      }

      map $ssl_preread_server_name $push_tls_dispatch {
        ${certificates.pushEndpointHost} 127.0.0.1:8447;
        default 127.0.0.1:9445;
      }

      # This listener receives no PROXY header. Match the bridge peer
      # address, which Incus pins to its NIC, not a client-supplied address.
      map $remote_addr $https_dispatch {
        ${lib.concatMapStringsSep "\n        " (ip: "${ip} $push_tls_dispatch;") pushClientIPv4s}
        ${lib.concatMapStringsSep "\n        " (ip: "${ip} 127.0.0.1:9445;") pushClientIPv6s}
        default $tls_dispatch;
      }

      server {
        listen 0.0.0.0:443;
        listen [::]:443 ipv6only=on;
        ssl_preread on;
        proxy_protocol on;
        proxy_pass $https_dispatch;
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
