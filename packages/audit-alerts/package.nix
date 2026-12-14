{ buildGoModule }:

buildGoModule {
  pname = "audit-alerts";
  version = "0.1.0";
  src = ./.;
  vendorHash = "sha256-JeZ7ywAjeunajx3lVPy84X+bfhQbTH+Qz5oG4ueY9Lc=";
  env.CGO_ENABLED = "0";
  meta.mainProgram = "audit-alerts";
}
