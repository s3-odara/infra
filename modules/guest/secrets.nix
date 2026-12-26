{
  config,
  guestName,
  hostName,
  lib,
  ...
}:

let
  cfg = config.infra.guest.secrets;
  sopsHelper = import ../sops.nix { inherit lib; };
  guestSops = sopsHelper.mkSopsConfig {
    label = "${hostName}/${guestName}";
    secretDir = ../../secrets/guests/${hostName}/${guestName};
    secretDirLabel = "secrets/guests/${hostName}/${guestName}";
  };
in
{
  options.infra.guest.secrets = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether this guest decrypts runtime secrets via sops-nix.";
    };

    ageRecipient = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = guestSops.ageRecipient;
      description = "Public age recipient for this guest read from secrets/guests/<host>/<guest>/recipient.txt.";
    };
  };

  config = lib.mkIf cfg.enable {
    inherit (guestSops) assertions sops;
  };
}
