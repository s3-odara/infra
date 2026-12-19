{ buildGoModule }:

buildGoModule {
  pname = "nix-store-dedup";
  version = "0.1.0";
  src = ./.;
  vendorHash = "sha256-YuQTOwrnkvn8GwrkBsGXPSpuhF7cZgr3CysFKipCshI=";
  env.CGO_ENABLED = "0";
  preCheck = ''
    go vet ./...
  '';
  meta.mainProgram = "nix-store-dedup";
}
