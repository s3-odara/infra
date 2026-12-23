{ sable-unwrapped }:
final: prev: {
  infra = (prev.infra or { }) // {
    inherit sable-unwrapped;
    audit-alerts = final.callPackage ../packages/audit-alerts/package.nix { };
    btrfs-root-usage = final.callPackage ../packages/btrfs-root-usage/package.nix { };
    eturnal = final.callPackage ../packages/eturnal/package.nix { };
    matrix-bot = final.callPackage ../packages/matrix-bot/package.nix { };
    meet-web = final.callPackage ../packages/meet-web/package.nix { };
    nix-store-dedup = final.callPackage ../packages/nix-store-dedup/package.nix { };
    notify-ntfy = final.callPackage ../packages/notify-ntfy/package.nix { };
    web-client-html = final.callPackage ../packages/web-client-html/package.nix { };
  };
}
