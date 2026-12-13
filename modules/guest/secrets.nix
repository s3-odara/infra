{
  config,
  guestName,
  hostName,
  lib,
  ...
}:

let
  cfg = config.infra.guest.secrets;
  hostSecretSource = ../../secrets/hosts/${hostName}/secrets.sops.yaml;
  hostInitialized = builtins.pathExists hostSecretSource;
  secretSource = ../../secrets/guests/${hostName}/${guestName}/secrets.sops.yaml;
  hasSecretFile = builtins.pathExists secretSource;
  recipientSource = ../../secrets/guests/${hostName}/${guestName}/recipient.txt;
  hasRecipientFile = builtins.pathExists recipientSource;
  ageRecipient =
    if hasRecipientFile then lib.strings.trim (builtins.readFile recipientSource) else "";
  # Once a host has its own SOPS file, require every secret-enabled guest on
  # that host to ship its encrypted file so accidental deletions fail evaluation.
  useBundledSecret = hostInitialized || hasSecretFile;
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
      default = ageRecipient;
      description = "Public age recipient for this guest read from secrets/guests/<host>/<guest>/recipient.txt.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !hostInitialized || hasSecretFile;
        message = "Missing encrypted secrets file for ${hostName}/${guestName}: secrets/guests/${hostName}/${guestName}/secrets.sops.yaml";
      }
      {
        assertion = !hostInitialized || hasRecipientFile;
        message = "Missing age recipient file for ${hostName}/${guestName}: secrets/guests/${hostName}/${guestName}/recipient.txt";
      }
      {
        assertion = !hasRecipientFile || lib.hasPrefix "age1" ageRecipient;
        message = "Invalid age recipient in secrets/guests/${hostName}/${guestName}/recipient.txt";
      }
    ];

    sops = {
      age = {
        keyFile = "/var/lib/sops-nix/key.txt";
        sshKeyPaths = [ ];
      };
      gnupg.sshKeyPaths = [ ];
      defaultSopsFile = if useBundledSecret then secretSource else "/var/lib/sops-nix/secrets.sops.yaml";
      defaultSopsFormat = "yaml";
      validateSopsFiles = useBundledSecret;
    };
  };
}
