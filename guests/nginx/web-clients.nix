{
  pkgs,
  sable-unwrapped,
  matrixHost,
  rtcHost,
  pushHost,
}:

let
  pushClientConfig = builtins.fromJSON (builtins.readFile ../../packages/sygnal/client-config.json);
  webClientHtml = pkgs.callPackage ../../packages/web-client-html/package.nix { };
  meetWebUncompressed = pkgs.callPackage ../../packages/meet-web/package.nix { };

  # Fixed styles injected by react-colorful and the patched drag-and-drop fix.
  # PDF.js only injects a font stylesheet when document.fonts is unavailable;
  # browsers supporting the CSP Level 3 directives below use its FontFace path.
  cinnyStyleHashes = "'sha256-I2px+fnpbN4E5+Djrj7aoTIyq9yyREkuVl19f4Sye9A=' 'sha256-gE6f9B7Di/6xvPsuFkoYXxNapPKVLAmRBvP73rpQ9+Y='";
  clientCsp =
    {
      homeserver ? matrixHost,
      frameAncestors ? "'none'",
      styleDirectives ? [ "style-src 'self' 'unsafe-inline'" ],
      frameSrc ? "'self'",
      federatedCalls ? false,
      extraConnectSrc ? [ ],
    }:
    hashes:
    let
      homeserverSrc = if homeserver == null then "" else " https://${homeserver}";
      # Federated MatrixRTC calls connect to remote LiveKit SFUs (wss:) and
      # fetch LiveKit JWTs / validate endpoints on remote servers (https:).
      defaultConnectSrc =
        if federatedCalls then
          [
            "https:"
            "wss:"
          ]
        else
          (if homeserver == null then [ ] else [ "https://${homeserver}" ])
          ++ [
            "https://${rtcHost}"
            "wss://${rtcHost}"
          ];
      connectSrc = builtins.concatStringsSep " " ([ "'self'" ] ++ defaultConnectSrc ++ extraConnectSrc);
    in
    builtins.concatStringsSep "; " (
      [
        "default-src 'none'"
        "base-uri 'none'"
        "object-src 'none'"
        "form-action 'self'"
        "frame-ancestors ${frameAncestors}"
        "script-src 'self' 'wasm-unsafe-eval' ${hashes}"
        "script-src-attr 'none'"
      ]
      ++ styleDirectives
      ++ [
        "font-src 'self' data:"
        "worker-src 'self' blob:"
        "manifest-src 'self'"
        "img-src 'self' data: blob:${homeserverSrc}"
        "media-src 'self' blob:${homeserverSrc}"
        "connect-src ${connectSrc}"
      ]
      ++ (if frameSrc == null then [ ] else [ "frame-src ${frameSrc}" ])
    );

  sableCsp = clientCsp {
    frameSrc = null; # Fall back to default-src 'none'.
    federatedCalls = true;
    extraConnectSrc = [ "blob:" ];
  };
  cinnyCsp = clientCsp {
    frameAncestors = "'self'";
    styleDirectives = [
      "style-src 'self' ${cinnyStyleHashes}"
      "style-src-elem 'self' ${cinnyStyleHashes}"
      "style-src-attr 'none'"
    ];
  };
  cinnyCallCsp = clientCsp {
    frameAncestors = "'self'";
    federatedCalls = true;
  };
  elementCsp = clientCsp {
    frameAncestors = "'self'";
    frameSrc = "'self' blob:";
  };
  elementEmbeddedCallCsp = clientCsp {
    frameAncestors = "'self'";
    frameSrc = "'self' blob:";
    federatedCalls = true;
  };
  meetCsp = builtins.concatStringsSep "; " [
    "default-src 'none'"
    "base-uri 'none'"
    "object-src 'none'"
    "form-action 'self'"
    "frame-ancestors 'none'"
    "script-src 'self'"
    "script-src-attr 'none'"
    "style-src 'self'"
    "style-src-attr 'none'"
    "worker-src 'self'"
    "img-src 'self'"
    "media-src 'self' blob:"
    "connect-src 'self' https://${rtcHost} wss://${rtcHost}"
  ];

  # Hash the served document(s), keeping hashes inside the script-src directive.
  writeCsp =
    {
      html,
      output,
      policy,
    }:
    ''
      hashes="$(web-client-html hashes ${html})"
      printf '%s\n' "${policy "$hashes"}" > ${output}
    '';

  precompressStaticAssets = pkgs.writeShellScript "precompress-static-assets" ''
    set -euo pipefail

    ${pkgs.findutils}/bin/find "$1" -type f -size +256c \
      \( -iname '*.css' -o -iname '*.csv' -o -iname '*.html' -o -iname '*.js' \
      -o -iname '*.json' -o -iname '*.map' -o -iname '*.mjs' -o -iname '*.otf' \
      -o -iname '*.svg' -o -iname '*.ttf' -o -iname '*.txt' -o -iname '*.vtt' \
      -o -iname '*.wasm' -o -iname '*.webmanifest' -o -iname '*.xml' \) \
      -print0 | while IFS= read -r -d "" file; do
        [[ -e "$file.gz" ]] || ${pkgs.gzip}/bin/gzip -9 -n -k "$file"
        [[ -e "$file.br" ]] || ${pkgs.brotli}/bin/brotli -q 9 -k "$file"
      done
  '';

  sable = pkgs.runCommand "sable-${sable-unwrapped.version}-odarah" { } ''
    cp -R ${sable-unwrapped} "$out"
    chmod -R u+w "$out"
    for file in index.html 404.html service-worker.js manifest.webmanifest; do
      test -s "$out/$file"
    done
    test -d "$out/_app/immutable"
    ${pkgs.findutils}/bin/find "$out" -type f \( -name '*.gz' -o -name '*.br' \) -delete
    cat > "$out/config.json" <<'JSON'
    {
      "branding": { "appName": "Sable" },
      "defaultHomeserver": 0,
      "homeserverList": ["${matrixHost}"],
      "allowCustomHomeservers": false,
      "disableAccountSwitcher": false,
      "hideUsernamePasswordFields": false,
      "pushNotificationDetails": {
        "pushNotifyUrl": "https://${pushHost}/_matrix/push/v1/notify",
        "vapidPublicKey": "${pushClientConfig.vapidPublicKey}",
        "webPushAppID": "${pushClientConfig.webPushAppID}"
      },
      "featuredCommunities": { "servers": [] }
    }
    JSON
    # Deployment headers are owned by this IaC, not the upstream files.
    rm "$out/csp.caddy" "$out/_headers"
    ${precompressStaticAssets} "$out"
  '';

  cinny = pkgs.runCommand "cinny-${pkgs.cinny-unwrapped.version}-odarah" { } ''
    cp -R ${pkgs.cinny-unwrapped} "$out"
    chmod -R u+w "$out"
    ${pkgs.findutils}/bin/find "$out" -type f \( -name '*.gz' -o -name '*.br' \) -delete
    # Keep the separate gate for Cinny's runtime-injected drag style.
    printf '%s  %s\n' d72f255683f276334919c82981928bc66cd78980f1c0055f505b94f49ff7e875 "$out/assets/index-CrhIbEmH.js" | ${pkgs.coreutils}/bin/sha256sum -c -
    substituteInPlace "$out/assets/index-CrhIbEmH.js" \
      --replace-fail \
        'document.head.appendChild(t),(e=t.sheet)===null||e===void 0||e.insertRule("* { pointer-events: none !important; }")' \
        't.textContent="* { pointer-events: none !important; }",document.head.appendChild(t)'
    cat > "$out/config.json" <<'JSON'
    {
      "defaultHomeserver": 0,
      "homeserverList": ["${matrixHost}"],
      "allowCustomHomeservers": false,
      "featuredCommunities": { "openAsDefault": false, "spaces": [], "rooms": [], "servers": [] },
      "hashRouter": { "enabled": false, "basename": "/" }
    }
    JSON
    ${precompressStaticAssets} "$out"
  '';

  elementConfig = {
    default_server_config."m.homeserver" = {
      base_url = "https://${matrixHost}";
      server_name = matrixHost;
    };
    disable_custom_urls = true;
    disable_guests = true;
    disable_3pid_login = true;
    integrations_ui_url = null;
    integrations_rest_url = null;
    integrations_widgets_urls = null;
    room_directory.servers = [ ];
    map_style_url = null;
    element_call = {
      disable = false;
      use_exclusively = true;
    };
  };
  elementConfigFile = pkgs.writeText "element-config.json" (builtins.toJSON elementConfig);
  meet = pkgs.runCommand "meet-odarah" { } ''
    mkdir -p "$out"
    cp -R ${meetWebUncompressed}/. "$out/"
    chmod -R u+w "$out"
    ${precompressStaticAssets} "$out"
  '';
  element =
    pkgs.runCommand "element-web-${pkgs.element-web-unwrapped.version}-odarah"
      { nativeBuildInputs = [ webClientHtml ]; }
      ''
        mkdir -p "$out"
        cp -R ${pkgs.element-web-unwrapped}/. "$out/"
        chmod -R u+w "$out"
        web-client-html remove-meta-csp "$out/index.html"
        ${pkgs.findutils}/bin/find "$out" -type f \( -name '*.gz' -o -name '*.br' \) -delete
        cp ${elementConfigFile} "$out/config.json"
        ${precompressStaticAssets} "$out"
      '';

  cspPolicies = pkgs.runCommand "web-client-csp" { nativeBuildInputs = [ webClientHtml ]; } ''
    mkdir -p "$out"
    printf '%s\n' "default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" > "$out/landing.csp"
    # Include every generated SvelteKit page, including the SPA fallback.
    ${writeCsp {
      html = "${sable}";
      output = ''"$out/sable.csp"'';
      policy = sableCsp;
    }}
    ${writeCsp {
      html = "${cinny}/index.html";
      output = ''"$out/cinny.csp"'';
      policy = cinnyCsp;
    }}
    ${writeCsp {
      html = "${cinny}/public/element-call/index.html";
      output = ''"$out/cinny-call.csp"'';
      policy = cinnyCallCsp;
    }}
    ${writeCsp {
      html = "${element}/index.html";
      output = ''"$out/element.csp"'';
      policy = elementCsp;
    }}
    ${writeCsp {
      html = "${element}/widgets/element-call/index.html";
      output = ''"$out/element-embedded-call.csp"'';
      policy = elementEmbeddedCallCsp;
    }}
    printf '%s\n' "${meetCsp}" > "$out/meet.csp"
  '';
in
{
  inherit
    sable
    cinny
    element
    meet
    cspPolicies
    ;
}
