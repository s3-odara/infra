{
  description = "NixOS + Incus infrastructure";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable-small";

    # Use upstream packaging and its own nixpkgs, not the system package set.
    # Stable-release policy and approved exceptions: docs/operations.md.
    sable-next.url = "git+https://git.sable.moe/SableClient/sable-next?ref=refs/tags/v26.12.3&rev=f707103f1fa9357d946a8e1463277c4b37948dab&shallow=1";

    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    nixos-images = {
      url = "github:nix-community/nixos-images";
      inputs.nixos-unstable.follows = "nixpkgs";
    };

    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      disko,
      nixos-images,
      sable-next,
      sops-nix,
      ...
    }:
    let
      sableUnwrapped = sable-next.packages.x86_64-linux.sable-unwrapped;
      infraOverlay = import ./modules/overlay.nix { sable-unwrapped = sableUnwrapped; };
      pkgs = nixpkgs.legacyPackages.x86_64-linux.extend infraOverlay;
      topology = builtins.fromJSON (builtins.readFile ./topology.json);

      mkHost =
        host:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs.configurationName = host;

          modules = [
            disko.nixosModules.disko
            sops-nix.nixosModules.sops
            { nixpkgs.overlays = [ infraOverlay ]; }
            ./modules/host
            ./hosts/${host}/configuration.nix
          ];
        };

      hostConfigurations = builtins.mapAttrs (host: _: mkHost host) topology.hosts;

      kexecInstaller =
        (nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            nixos-images.nixosModules.kexec-installer
            {
              disabledModules = [
                (nixos-images.outPath + "/nix/restore-remote-access.nix")
                (nixos-images.outPath + "/nix/zfs-minimal.nix")
              ];
              imports = [
                nixos-images.nixosModules.noninteractive
                ./modules/nixos-images/restore-remote-access.nix
              ];
              boot.supportedFilesystems.zfs = false;
              system.kexec-installer.name = "nixos-kexec-installer-noninteractive";
            }
          ];
        }).config.system.build.kexecInstallerTarball;
    in
    {
      formatter.x86_64-linux = pkgs.nixfmt;
      checks.x86_64-linux = {
        inherit (pkgs.infra) check-sygnal-pins nix-store-dedup;
      };

      packages.x86_64-linux = {
        inherit (pkgs)
          age
          curl
          gh
          gnupg
          jq
          mkpasswd
          nixos-anywhere
          opentofu
          shellcheck
          shfmt
          sops
          ;
        inherit (pkgs.infra)
          check-sygnal-pins
          eturnal
          matrix-bot
          nix-store-dedup
          sygnal
          web-client-html
          ;
        kexec-installer = kexecInstaller;
        sable = sableUnwrapped;
      };

      nixosConfigurations = hostConfigurations // {

        prosody = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs.configurationName = "prosody";
          modules = [
            sops-nix.nixosModules.sops
            ./modules/guest
            ./modules/guest/secrets.nix
            ./guests/prosody/configuration.nix
          ];
        };

        knot = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs.configurationName = "knot";
          modules = [
            sops-nix.nixosModules.sops
            ./modules/guest
            ./modules/guest/secrets.nix
            ./guests/knot/configuration.nix
          ];
        };

        nginx = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            configurationName = "nginx";
            sable-unwrapped = sable-next.packages.x86_64-linux.sable-unwrapped;
          };
          modules = [
            sops-nix.nixosModules.sops
            ./modules/guest
            ./modules/guest/secrets.nix
            ./guests/nginx/configuration.nix
          ];
        };

        tuwunel = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs.configurationName = "tuwunel";
          modules = [
            sops-nix.nixosModules.sops
            ./modules/guest
            ./modules/guest/secrets.nix
            ./guests/tuwunel/configuration.nix
          ];
        };

        sygnal = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs.configurationName = "sygnal";
          modules = [
            sops-nix.nixosModules.sops
            ./modules/guest
            ./modules/guest/secrets.nix
            ./guests/sygnal/configuration.nix
          ];
        };

        radicale = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs.configurationName = "radicale";
          modules = [
            sops-nix.nixosModules.sops
            ./modules/guest
            ./modules/guest/secrets.nix
            ./guests/radicale/configuration.nix
          ];
        };

        rtc = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs.configurationName = "rtc";
          modules = [
            sops-nix.nixosModules.sops
            ./modules/guest
            ./modules/guest/secrets.nix
            ./guests/rtc/configuration.nix
          ];
        };

        wireguard = nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs.configurationName = "wireguard";
          modules = [
            ./modules/guest
            ./guests/wireguard/configuration.nix
          ];
        };
      };
    };
}
