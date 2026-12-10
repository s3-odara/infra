let
  cachix = builtins.fromJSON (builtins.readFile ../cachix.json);
in
{
  nix.settings = {
    extra-substituters = [ "https://${cachix.cache_name}.cachix.org" ];
    extra-trusted-public-keys = [ cachix.public_key ];
  };
}
