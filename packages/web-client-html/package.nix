{ buildGoModule }:

buildGoModule {
  pname = "web-client-html";
  version = "0.1.0";
  src = ./.;
  vendorHash = "sha256-gcnowoXyMKEBIkGNGbtpRI9uIDTKefmFHhLKP4meqhg=";
  env.CGO_ENABLED = "0";
  preCheck = ''
    go vet ./...
  '';
  meta.mainProgram = "web-client-html";
}
