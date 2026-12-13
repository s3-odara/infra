{ config, lib, ... }:

let
  cfg = config.infra.host.disko;
  btrfsMountOptions = [
    "compress=zstd"
    "noatime"
  ];
in
{
  options.infra.host.disko = {
    device = lib.mkOption {
      type = lib.types.str;
      description = "Primary block device path for the host system disk.";
    };

    bootMode = lib.mkOption {
      type = lib.types.enum [
        "bios"
        "uefi"
      ];
      description = "Boot firmware mode for the host system disk.";
    };
  };

  config = {
    boot.loader =
      if cfg.bootMode == "uefi" then
        {
          systemd-boot = {
            enable = true;
            bootCounting.enable = true;
            editor = false;
          };
          efi.canTouchEfiVariables = true;
        }
      else
        {
          grub.enable = true;
        };

    disko.devices.disk.main = {
      type = "disk";
      inherit (cfg) device;

      content = {
        type = "gpt";

        partitions =
          (
            if cfg.bootMode == "uefi" then
              {
                ESP = {
                  size = "512M";
                  type = "EF00";

                  content = {
                    type = "filesystem";
                    format = "vfat";
                    mountpoint = "/boot";
                    mountOptions = [ "umask=0077" ];
                  };
                };
              }
            else
              {
                boot = {
                  size = "1M";
                  type = "EF02";
                };
              }
          )
          // {
            root = {
              size = "100%";

              content = {
                type = "btrfs";
                extraArgs = [ "-f" ];

                subvolumes = {
                  "@" = {
                    mountpoint = "/";
                    mountOptions = btrfsMountOptions;
                  };

                  "@nix" = {
                    mountpoint = "/nix";
                    mountOptions = btrfsMountOptions;
                  };

                  "@incus" = {
                    mountpoint = "/var/lib/incus-storage";
                    mountOptions = btrfsMountOptions;
                  };
                };
              };
            };
          };
      };
    };
  };
}
