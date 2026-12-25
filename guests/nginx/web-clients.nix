{
  pkgs,
  matrixHost,
  rtcHost,
}:

let
  webClientHtml = pkgs.infra.web-client-html;
  meetWebUncompressed = pkgs.infra.meet-web;

  cinnyDragStyle = "* { pointer-events: none !important; }";
  cinnyDragStyleHash = builtins.convertHash {
    hash = builtins.hashString "sha256" cinnyDragStyle;
    hashAlgo = "sha256";
    toHashFormat = "sri";
  };

  # Fixed styles injected by react-colorful and the patched drag-and-drop fix.
  # PDF.js only injects a font stylesheet when document.fonts is unavailable;
  # browsers supporting the CSP Level 3 directives below use its FontFace path.
  cinnyStyleHashes = "'sha256-I2px+fnpbN4E5+Djrj7aoTIyq9yyREkuVl19f4Sye9A=' '${cinnyDragStyleHash}'";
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

  sable = pkgs.runCommand "sable-${pkgs.sable-next-unwrapped.version}-odarah" { } ''
    cp -R ${pkgs.sable-next-unwrapped} "$out"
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
      "featuredCommunities": { "servers": [] }
    }
    JSON
    # Deployment headers are owned by this IaC, not the upstream files.
    rm "$out/csp.caddy" "$out/_headers"
    ${precompressStaticAssets} "$out"
  '';

  cinny =
    pkgs.runCommand "cinny-${pkgs.cinny-unwrapped.version}-odarah" { DRAG_STYLE_CSS = cinnyDragStyle; }
      ''
        cp -R ${pkgs.cinny-unwrapped} "$out"
        chmod -R u+w "$out"
        ${pkgs.findutils}/bin/find "$out" -type f \( -name '*.gz' -o -name '*.br' \) -delete
        # Locate and patch Cinny's runtime-injected drag style in a single pass,
        # capturing minified identifiers so Vite chunk or variable renames do not
        # break builds while still enforcing an exact single-site match for CSP.
        shopt -s nullglob
        ${pkgs.perl}/bin/perl -e '
          use strict;
          use warnings;

          die "no Cinny JS assets found\n" unless @ARGV;
          my $raw_css = $ENV{DRAG_STYLE_CSS};
          my $css = quotemeta $raw_css;
          my $ident = qr/[A-Za-z_\$][\w\$]*/;
          my $re = qr/document\.head\.appendChild\(($ident)\),\(($ident)=\1\.sheet\)===null\|\|\2===void 0\|\|\2\.insertRule\("$css"\)/;
          my $count = 0;

          for my $file (@ARGV) {
            open my $in, "<:raw", $file or die "$file: $!\n";
            local $/;
            my $src = <$in>;
            close $in;
            my $n = ($src =~ s/$re/$1.textContent="$raw_css",document.head.appendChild($1)/g);
            if ($n) {
              $count += $n;
              open my $out_fh, ">:raw", $file or die "$file: $!\n";
              print {$out_fh} $src;
              close $out_fh or die "$file: $!\n";
            }
          }
          die "expected exactly 1 Cinny drag style match, found $count\n" unless $count == 1;
        ' "$out"/assets/*.js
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
