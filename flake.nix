{
  description = "NixOS + Incus infrastructure";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable-small";

    # Use upstream packaging and its own nixpkgs, not the system package set.
    # Stable-release policy and approved exceptions: docs/operations.md.
    sable-next.url = "git+https://git.sable.moe/SableClient/sable-next?ref=refs/tags/v26.12.3&rev=f707103f1fa9357d946a8e1463277c4b37948dab&shallow=1";

    # Temporary until nixpkgs packages 2.1.1. Keep upstream's dependency pins.
    # Build in our CI without adding upstream binary caches or trusted keys.
    tuwunel.url = "git+https://github.com/matrix-construct/tuwunel?ref=refs/tags/v2.1.1&rev=a5cef0cbd84a516c4cc4275891abbadfd352ee6b&shallow=1";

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
      tuwunel,
      ...
    }:
    let
      sableUnwrapped = sable-next.packages.x86_64-linux.sable-unwrapped;
      infraOverlay = import ./modules/overlay.nix { sable-unwrapped = sableUnwrapped; };
      pkgs = nixpkgs.legacyPackages.x86_64-linux.extend infraOverlay;

      kexecInstaller =
        (nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          modules = [
            nixos-images.nixosModules.kexec-installer
            nixos-images.nixosModules.noninteractive
            (
              { lib, pkgs, ... }:
              {
                # Keep out-of-tree filesystem modules (ZFS, bcachefs) out of the installer closure.
                disabledModules = [
                  (nixos-images.outPath + "/nix/zfs-minimal.nix")
                ];
                boot.kernelPackages = lib.mkForce pkgs.linuxPackages_latest;
                boot.supportedFilesystems.bcachefs = false;
                system.kexec-installer.name = "nixos-kexec-installer-noninteractive";
              }
            )
          ];
        }).config.system.build.kexecInstallerTarball;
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

      mkGuest =
        host: guest:
        nixpkgs.lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            configurationName = "${host}-${guest}";
            hostName = host;
            guestName = guest;
          };
          modules = [
            sops-nix.nixosModules.sops
            { nixpkgs.overlays = [ infraOverlay ]; }
            ./modules/guest
            ./guests/${guest}/configuration.nix
          ]
          ++ nixpkgs.lib.optional (guest == "tuwunel") (
            { pkgs, ... }:
            {
              services.matrix-tuwunel.package = tuwunel.packages.${pkgs.stdenv.hostPlatform.system}.default;
            }
          );
        };

      hostConfigurations = builtins.mapAttrs (host: _: mkHost host) topology.hosts;

      guestConfigurations = builtins.listToAttrs (
        nixpkgs.lib.concatLists (
          nixpkgs.lib.mapAttrsToList (
            host: hostCfg:
            map (guest: {
              name = "${host}-${guest}";
              value = mkGuest host guest;
            }) hostCfg.guests
          ) topology.hosts
        )
      );
    in
    {
      formatter.x86_64-linux = pkgs.nixfmt;
      checks.x86_64-linux = {
        inherit (pkgs.infra)
          audit-alerts
          matrix-bot
          nix-store-dedup
          web-client-html
          ;
        matrix-bot-lints = pkgs.infra.matrix-bot.overrideAttrs (old: {
          pname = "matrix-bot-lints";
          nativeBuildInputs = old.nativeBuildInputs ++ [
            pkgs.rustPackages.clippy
            pkgs.rustPackages.rustfmt
          ];
          doCheck = false;
          buildPhase = ''
            cargo fmt --all -- --check
            cargo clippy --workspace --all-targets --locked --offline
          '';
          installPhase = ''mkdir -p "$out"'';
        });
        meet-web-format = pkgs.runCommand "meet-web-format" { nativeBuildInputs = [ pkgs.oxfmt ]; } ''
          oxfmt --config ${./packages/meet-web/.oxfmtrc.json} --check ${./packages/meet-web/src}
          touch "$out"
        '';
      };

      packages.x86_64-linux = {
        inherit (pkgs)
          age
          curl
          gh
          go
          jq
          mkpasswd
          nixos-anywhere
          opentofu
          shellcheck
          shfmt
          sops
          ;
        inherit (pkgs.infra)
          audit-alerts
          eturnal
          matrix-bot
          nix-store-dedup
          web-client-html
          ;
        kexec-installer = kexecInstaller;
        sable = sableUnwrapped;
      };

      nixosConfigurations = hostConfigurations // guestConfigurations;
    };
}
