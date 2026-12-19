{
  config,
  hostName,
  lib,
  pkgs,
  ...
}:

let
  certificates = import ../../modules/certificates.nix { inherit lib; };
  topology = import ../../modules/topology.nix;
  systemdHardening = (import ../../modules/systemd-hardening.nix).service;
  matrixHost = "matrix.odarah.org";
  rtcHost = "rtc.matrix.odarah.org";
  webHosts = [
    "odarah.org"
    matrixHost
    "cinny.matrix.odarah.org"
    "element.matrix.odarah.org"
    "meet.odarah.org"
    rtcHost
    "sable.matrix.odarah.org"
    "dav.odarah.org"
  ];
  prosodyHosts = [
    "xmpp.odarah.org"
    "conference.xmpp.odarah.org"
    "share.xmpp.odarah.org"
  ];
  redirectHosts = lib.concatStringsSep " " (webHosts ++ prosodyHosts);
  pushEnabled = builtins.elem "push" topology.hosts.${hostName}.guests;
  pushHosts = lib.optionals pushEnabled certificates.pushDomains;
  pushAddress = topology.guestAddress "push";
  pushAddressIPv6 = topology.guestAddressIPv6 "push";
  caddyWebPorts = if pushEnabled then "{ 8447, 8448 }" else "8447";
  pushListenerOptions = lib.optionalString pushEnabled ''
    servers 127.0.0.1:8448 {
      name push-internal
      protocols h1
      listener_wrappers {
        proxy_protocol {
          fallback_policy require
        }
        tls
      }
    }
  '';
  prosodyAddress = topology.guestAddress "prosody";
  tuwunelAddress = topology.guestAddress "tuwunel";
  rtcAddress = topology.guestAddress "rtc";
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
    inherit pkgs matrixHost rtcHost;
    sable-unwrapped = pkgs.infra.sable-unwrapped;
  };

  caddyPackage = pkgs.caddy.withPlugins {
    plugins = [ "github.com/mholt/caddy-ratelimit@v0.1.0" ];
    hash = "sha256-Vup9N2cWtd3pznLRdFpzOnwHZ8QvbyKRfYl7t2b8EnM=";
  };

  caddyConfig = pkgs.runCommand "nginx-Caddyfile" { } ''
    substitute ${./Caddyfile} "$out" \
      --subst-var-by PUSH_LISTENER_OPTIONS ${lib.escapeShellArg pushListenerOptions} \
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
      --subst-var-by RTC_ADDRESS ${lib.escapeShellArg rtcAddress} \
      --subst-var-by RADICALE_ADDRESS ${lib.escapeShellArg radicaleAddress}
    ${lib.optionalString pushEnabled ''
      substitute ${./push.Caddyfile} push.Caddyfile \
        --subst-var-by PUSH_ADDRESS ${lib.escapeShellArg pushAddress} \
        --subst-var-by PUSH_ENDPOINT_HOST ${lib.escapeShellArg certificates.pushEndpointHost} \
        --subst-var-by TUWUNEL_ADDRESS ${lib.escapeShellArg tuwunelAddress} \
        --subst-var-by TUWUNEL_ADDRESS_IPV6 ${lib.escapeShellArg (topology.guestAddressIPv6 "tuwunel")}
      printf '\n' >> "$out"
      cat push.Caddyfile >> "$out"
    ''}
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
    inherit (certificates.profiles.nginx) domain;
    extraDomainNames = builtins.filter (
      domain: pushEnabled || !(builtins.elem domain certificates.pushDomains)
    ) certificates.profiles.nginx.extraDomainNames;
    group = "caddy";
    reloadServices = [ "caddy.service" ];
    serviceLabel = "nginx";
  };

  networking.nftables = {
    enable = true;
    tables.nginx-egress = {
      family = "inet";
      content = ''
        ${lib.optionalString pushEnabled ''
          chain push_input {
            type filter hook input priority filter; policy accept;
            # Keep the shared address from opening other nginx ports to Push.
            # Replies to Caddy's own connections to Push are unaffected.
            ip saddr ${pushAddress} ct direction original tcp dport 443 counter accept
            ip saddr ${pushAddress} ct direction original meta l4proto { tcp, udp } counter drop
            ip6 saddr ${pushAddressIPv6} ct direction original meta l4proto { tcp, udp } counter drop
          }
        ''}
        chain output {
          type filter hook output priority filter; policy accept;
          # Only nginx may reach the Caddy listeners that trust PROXY protocol.
          ip daddr 127.0.0.1 tcp dport ${caddyWebPorts} meta skuid != "${config.services.nginx.user}" counter reject
          meta skuid "${config.services.nginx.user}" jump nginx_egress
          meta skuid "caddy" jump caddy_egress
        }

        chain nginx_egress {
          # Preserve responses to TCP stream clients without granting arbitrary
          # established outbound connections to the Nginx worker UID.
          ct direction reply counter accept
          ip daddr 127.0.0.1 tcp dport ${caddyWebPorts} counter accept
          ip daddr 127.0.0.1 tcp dport { 9444, 9445, 9446 } counter accept
          ip daddr ${prosodyAddress} tcp dport 443 counter accept
          ip daddr ${rtcAddress} tcp dport 5349 counter accept
          counter reject with icmpx type admin-prohibited
        }

        chain caddy_egress {
          ct direction reply counter accept
          ip daddr ${tuwunelAddress} tcp dport { 8008, 8081 } counter accept
          ip daddr ${rtcAddress} tcp dport 7880 counter accept
          ip daddr ${radicaleAddress} tcp dport 5232 counter accept
          ${lib.optionalString pushEnabled "ip daddr ${pushAddress} tcp dport { 8080, 8082, 8083 } counter accept"}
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
    serviceConfig = systemdHardening // {
      RuntimeDirectory = "caddy";
      RuntimeDirectoryMode = "0700";
      LogsDirectoryMode = "0750";
      UMask = "0027";
      CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
      # Keep @chown: Caddy's file logger can preserve ownership on rotation.
      SystemCallFilter = systemdHardening.SystemCallFilter ++ [ "@chown" ];
      # Leave the ACME certificate readable.
      InaccessiblePaths = systemdHardening.InaccessiblePaths ++ [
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
        ${lib.concatMapStringsSep "\n        " (host: "${host} 127.0.0.1:8447;") (webHosts ++ pushHosts)}
        ${lib.concatMapStringsSep "\n        " (host: "${host} 127.0.0.1:9444;") prosodyHosts}
        turn.odarah.org 127.0.0.1:9446;
        default 127.0.0.1:9445;
      }

      ${lib.optionalString pushEnabled ''
        map $ssl_preread_server_name $push_tls_dispatch {
          ${certificates.pushEndpointHost} 127.0.0.1:8448;
          default 127.0.0.1:9445;
        }

        # This listener receives no PROXY header. Match the bridge peer
        # address, which Incus pins to its NIC, not a client-supplied address.
        map $remote_addr $https_dispatch {
          ${pushAddress} $push_tls_dispatch;
          ${pushAddressIPv6} 127.0.0.1:9445;
          default $tls_dispatch;
        }
      ''}
      server {
        listen 0.0.0.0:443;
        listen [::]:443 ipv6only=on;
        ssl_preread on;
        proxy_protocol on;
        proxy_pass ${if pushEnabled then "$https_dispatch" else "$tls_dispatch"};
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
