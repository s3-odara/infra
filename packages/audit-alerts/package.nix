{ buildGoModule }:

buildGoModule {
  pname = "audit-alerts";
  version = "0.1.0";
  src = ./.;
  vendorHash = "sha256-OIclCNcs/lfha8g5woe8PUvQxuai7VeFtFmqsvWUtoQ=";
  env.CGO_ENABLED = "0";
  preCheck = ''
    go vet ./...
  '';
  meta.mainProgram = "audit-alerts";
}
