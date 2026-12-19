{ buildGoModule }:

buildGoModule {
  pname = "audit-alerts";
  version = "0.1.0";
  src = ./.;
  vendorHash = "sha256-YuQTOwrnkvn8GwrkBsGXPSpuhF7cZgr3CysFKipCshI=";
  env.CGO_ENABLED = "0";
  preCheck = ''
    go vet ./...
  '';
  meta.mainProgram = "audit-alerts";
}
