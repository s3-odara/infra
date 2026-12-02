{
  fetchurl,
  gnutar,
  runCommand,
}:

let
  livekitClientVersion = "2.26.1";
  livekitClientTarball = fetchurl {
    url = "https://registry.npmjs.org/livekit-client/-/livekit-client-${livekitClientVersion}.tgz";
    hash = "sha256-N4vA/xs5Fmw0MxOHaGPfjlwZvMnxZUBg4sGHfxyg5NA=";
  };
in
runCommand "meet-web-${livekitClientVersion}" { } ''
  mkdir -p "$out/assets"
  cp ${./index.html} "$out/index.html"
  cp ${./styles.css} "$out/assets/styles.css"
  cp ${./app.js} "$out/assets/app.js"
  ${gnutar}/bin/tar -xzOf ${livekitClientTarball} package/dist/livekit-client.umd.js \
    > "$out/assets/livekit-client.umd.js"
  ${gnutar}/bin/tar -xzOf ${livekitClientTarball} package/dist/livekit-client.e2ee.worker.js \
    > "$out/assets/livekit-client.e2ee.worker.js"
  test -s "$out/assets/livekit-client.umd.js"
  test -s "$out/assets/livekit-client.e2ee.worker.js"
''
