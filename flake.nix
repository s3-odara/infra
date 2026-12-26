{
  description = "NixOS + Incus infrastructure";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable-small";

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
      sops-nix,
      ...
    }:
    let
      infraOverlay = import ./modules/overlay.nix;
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
          ];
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
      allConfigurations = hostConfigurations // guestConfigurations;
      validatedSopsManifests = nixpkgs.lib.filterAttrs (
        _: cfg: cfg.config.sops.secrets != { } && cfg.config.sops.validateSopsFiles
      ) allConfigurations;
      validatedSopsUsersManifests = nixpkgs.lib.filterAttrs (
        _: cfg:
        cfg.config.sops.validateSopsFiles
        && nixpkgs.lib.any (s: s.neededForUsers) (builtins.attrValues cfg.config.sops.secrets)
      ) allConfigurations;
    in
    {
      formatter.x86_64-linux = pkgs.nixfmt;
      checks.x86_64-linux = {
        inherit (pkgs.infra)
          audit-alerts
          matrix-bot
          meet-web
          nix-store-dedup
          web-client-html
          ;
        meet-web-format = pkgs.runCommand "meet-web-format" { nativeBuildInputs = [ pkgs.oxfmt ]; } ''
          oxfmt --config ${./packages/meet-web/.oxfmtrc.json} --check ${./packages/meet-web/src}
          touch "$out"
        '';
        sops-manifests = pkgs.linkFarm "sops-manifests" (
          nixpkgs.lib.mapAttrsToList (name: cfg: {
            inherit name;
            path = cfg.config.system.build.sops-nix-manifest;
          }) validatedSopsManifests
          ++ nixpkgs.lib.mapAttrsToList (name: cfg: {
            name = "${name}-users";
            path = cfg.config.system.build.sops-nix-users-manifest;
          }) validatedSopsUsersManifests
        );
      };

      packages.x86_64-linux = {
        inherit (pkgs)
          age
          gh
          go
          jq
          mkpasswd
          nixos-anywhere
          opentofu
          shellcheck
          shfmt
          sops
          wireguard-tools
          ;
        inherit (pkgs.infra)
          audit-alerts
          eturnal
          matrix-bot
          meet-web
          nix-store-dedup
          web-client-html
          ;
        kexec-installer = kexecInstaller;
      };

      nixosConfigurations = allConfigurations;
    };
}
