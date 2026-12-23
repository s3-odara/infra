{
  aws-lc,
  cacert,
  clippy,
  pkg-config,
  rustPlatform,
  rustfmt,
  sqlite,
  stdenv,
}:

rustPlatform.buildRustPackage {
  pname = "matrix-bot";
  version = "0.1.0";
  src = ./.;
  cargoLock.lockFile = ./Cargo.lock;
  meta.mainProgram = "matrix-bot";
  nativeBuildInputs = [ pkg-config ];
  buildInputs = [
    aws-lc
    sqlite
  ];
  # reqwest loads system roots when constructing even an HTTP-only test client.
  nativeCheckInputs = [
    cacert
    clippy
    rustfmt
  ];
  preCheck = ''
    cargo fmt --all -- --check
    cargo clippy \
      -j "$NIX_BUILD_CORES" \
      --workspace \
      --all-targets \
      --locked \
      --offline \
      --profile "$cargoCheckType" \
      --target ${stdenv.hostPlatform.rust.rustcTargetSpec} \
      -- -D warnings
  '';
}
