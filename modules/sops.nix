{ lib }:
{
  mkSopsConfig =
    {
      label,
      secretDir,
      secretDirLabel,
    }:
    let
      secretSource = secretDir + "/secrets.sops.yaml";
      recipientSource = secretDir + "/recipient.txt";
      identitySource = secretDir + "/identity.sops.json";
      hasSecretFile = builtins.pathExists secretSource;
      hasRecipientFile = builtins.pathExists recipientSource;
      hasIdentityFile = builtins.pathExists identitySource;
      hasIdentity = hasRecipientFile || hasIdentityFile;
      ageRecipient =
        if hasRecipientFile then lib.strings.trim (builtins.readFile recipientSource) else "";
    in
    {
      inherit ageRecipient hasSecretFile;

      assertions = [
        {
          assertion = !hasIdentity || hasSecretFile;
          message = "Missing encrypted secrets file for ${label}: ${secretDirLabel}/secrets.sops.yaml";
        }
        {
          assertion = !hasSecretFile || (hasRecipientFile && hasIdentityFile);
          message = "Incomplete SOPS identity for ${label}: expected both recipient.txt and identity.sops.json";
        }
        {
          assertion = !hasRecipientFile || lib.hasPrefix "age1" ageRecipient;
          message = "Invalid age recipient in ${secretDirLabel}/recipient.txt";
        }
      ];

      sops = {
        age = {
          keyFile = "/var/lib/sops-nix/key.txt";
          sshKeyPaths = [ ];
        };
        gnupg.sshKeyPaths = [ ];
        defaultSopsFile = if hasSecretFile then secretSource else "/var/lib/sops-nix/secrets.sops.yaml";
        defaultSopsFormat = "yaml";
        validateSopsFiles = hasSecretFile;
      };
    };
}
