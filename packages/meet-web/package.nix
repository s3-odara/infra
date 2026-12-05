{
  esbuild,
  importNpmLock,
  lib,
  nodejs,
  stdenvNoCC,
  typescript,
}:

stdenvNoCC.mkDerivation {
  pname = "meet-web";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./index.html
      ./styles.css
      ./package.json
      ./package-lock.json
      ./tsconfig.json
      ./src
    ];
  };

  npmDeps = importNpmLock {
    npmRoot = ./.;
  };

  nativeBuildInputs = [
    esbuild
    importNpmLock.npmConfigHook
    nodejs
    typescript
  ];

  buildPhase = ''
    runHook preBuild

    tsc --noEmit -p tsconfig.json
    esbuild src/main.tsx \
      --bundle \
      --minify \
      --format=iife \
      --target=es2022 \
      --outfile=app.js

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/assets"
    cp index.html "$out/index.html"
    cp styles.css "$out/assets/styles.css"
    cp app.js "$out/assets/app.js"
    cp node_modules/livekit-client/dist/livekit-client.e2ee.worker.js \
      "$out/assets/livekit-client.e2ee.worker.js"
    test -s "$out/assets/app.js"
    test -s "$out/assets/livekit-client.e2ee.worker.js"

    runHook postInstall
  '';
}
