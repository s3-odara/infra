set positional-arguments

repo_root := justfile_directory()

# Show help. Run `just help manage-secrets` for secret management usage
help topic="":
    #!/usr/bin/env bash
    set -euo pipefail

    case "$1" in
      "")
        cat <<'EOF'
    infra tasks

    Usage:
      just <command> [arguments]

    Commands:
      check                   Validate the configuration statically
      collect-logs            Collect logs and runtime information from a host
      install-host            Install a NixOS host
      deploy-guest-closures   Build and remotely activate guests on a host
      manage-secrets          Manage host and guest secrets

      apply-tofu              Apply only the Incus OpenTofu configuration
      apply-cloudflare        Apply the Cloudflare R2 policies locally
      apply-github            Apply the GitHub repository settings locally
      upgrade-guests          Upgrade guest configurations
      upgrade-host            Upgrade the host configuration
      regenerate-sops         Regenerate .sops.yaml
      update-eturnal          Update eturnal and its locked dependencies
      update-go               Update Go module dependencies and Nix vendor hashes
      update-providers        Update OpenTofu provider locks
      update-sygnal           Update Sygnal
      update-web-clients      Update Sable
      update-flake            Update flake inputs and generated files

    Examples:
      just install-host mecha-vultr root@HOST
      just collect-logs aracha-ovh
      just apply-tofu
      just upgrade-guests
      just apply-github
      just manage-secrets init prosody
      just manage-secrets init host

    Run `just help manage-secrets` for secret management usage.
    EOF
        ;;
      manage-secrets)
        cat <<'EOF'
    Usage:
      just manage-secrets [--target USER@HOST] <init|restore> <GUEST|host>

    The name "host" is reserved for host secrets.

    Examples:
      just manage-secrets init prosody
      just manage-secrets init host
    EOF
        ;;
      *)
        printf 'Unknown help topic: %s\n' "$1" >&2
        printf 'Available topics: manage-secrets\n' >&2
        exit 1
        ;;
    esac

check: _check-nix _check-tofu _check-shell _check-sops

_check-nix:
    nix flake check "git+file://{{ repo_root }}"
    nix eval --json "git+file://{{ repo_root }}#nixosConfigurations" --apply 'configs: builtins.mapAttrs (_: cfg: cfg.config.system.build.toplevel.drvPath) configs' >/dev/null
    git ls-files -z -- '*.nix' | xargs -0 -r nix fmt -- --check

_check-tofu:
    nix shell "git+file://{{ repo_root }}#opentofu" "git+file://{{ repo_root }}#jq" -c sh -eu -c '\
      tofu=$(command -v tofu); \
      for dir in tofu cloudflare github; do \
        "$tofu" -chdir="$dir" fmt -check -recursive; \
        "$tofu" -chdir="$dir" init -backend=false -lockfile=readonly; \
        "$tofu" -chdir="$dir" validate; \
      done; \
      for host in $(jq -er ".hosts | keys[]" topology.json); do \
        "$tofu" -chdir=tofu test -var="host=$host"; \
      done'

_check-shell:
    find scripts modules packages -type f -name '*.sh' -print0 | xargs -0 -r bash -n
    find scripts modules packages -type f -name '*.sh' -print0 | xargs -0 -r nix shell "git+file://{{ repo_root }}#shfmt" -c shfmt -d -i 2
    find scripts modules packages -type f -name '*.sh' -print0 | xargs -0 -r nix shell "git+file://{{ repo_root }}#shellcheck" -c shellcheck -x
    bash scripts/tests/log-collection.sh

_check-sops:
    ./scripts/regenerate-sops.sh --check

deploy-guest-closures host:
    ./scripts/deploy-guest-closures.sh "$@"

# Run from the management terminal; only privileged collection prompts for doas.
collect-logs host local_parent="log-collections":
    bash "{{ repo_root }}/scripts/collect-logs.sh" "$@"

apply-tofu:
    doas /run/current-system/sw/bin/tofu -chdir=tofu init
    doas /run/current-system/sw/bin/tofu -chdir=tofu apply -var="host=$(hostname -s)"

apply-cloudflare:
    #!/usr/bin/env bash
    set -euo pipefail
    : "${CLOUDFLARE_API_TOKEN:?Set CLOUDFLARE_API_TOKEN on the administrator workstation}"
    nix shell "git+file://{{ repo_root }}#opentofu" -c tofu -chdir=cloudflare init
    nix shell "git+file://{{ repo_root }}#opentofu" -c tofu -chdir=cloudflare apply

apply-github *tofu_args:
    #!/usr/bin/env bash
    set -euo pipefail

    encrypted_key="{{ repo_root }}/secrets/github-apps/infra-tofu.private-key.sops.json"
    nix shell "git+file://{{ repo_root }}#sops" "git+file://{{ repo_root }}#opentofu" -c \
      bash -euc '
        export TF_VAR_github_app_pem_file="$(
          sops decrypt --input-type json --output-type binary "$1"
        )"
        shift
        unset GITHUB_TOKEN GH_TOKEN
        tofu -chdir=github init
        tofu -chdir=github apply "$@"
      ' bash "$encrypted_key" "$@"

upgrade-guests *guests:
    nix shell "git+file://{{ repo_root }}#jq" -c ./scripts/guests.sh "$@"

upgrade-host:
    #!/usr/bin/env -S nix shell "git+file://{{ repo_root }}#jq" -c bash
    set -euo pipefail

    # shellcheck source=scripts/lib.sh
    source "{{ repo_root }}/scripts/lib.sh"
    infra_prefetch_github_main || { echo "upgrade-host: failed to prefetch GitHub main snapshot" >&2; exit 1; }
    echo "Using GitHub main commit $main_commit from $main_source"
    flake="github:s3-odara/infra/$main_commit#$(hostname -s)"
    doas nixos-rebuild switch --flake "$flake"

    booted="$(readlink -f /run/booted-system)"
    built="$(readlink -f /nix/var/nix/profiles/system)"

    if [[ "$booted" != "$built" ]]; then
      echo "Host generation changed; reboot to apply kernel, systemd, or Incus/LXC updates."
    fi

manage-secrets *args:
    ./scripts/secrets.sh "$@"

# 全recipient.txtから.sops.yamlを再生成する
regenerate-sops:
    ./scripts/regenerate-sops.sh

install-host configuration target:
    ./scripts/install-host.sh "$@"

# eturnal本体と固定したErlang依存を更新する
update-eturnal:
    nix shell "git+file://{{ repo_root }}#gh" "git+file://{{ repo_root }}#jq" -c ./scripts/update-eturnal.sh

# Goパッケージの依存とvendorHashを更新する。Go本体はupdate-flakeで更新する
update-go:
    nix shell "git+file://{{ repo_root }}#go" -c ./scripts/update-go.sh

# OpenTofu providerを更新する
update-providers:
    #!/usr/bin/env bash
    set -euo pipefail

    nix shell "git+file://{{ repo_root }}#opentofu" -c sh -euc '
      for dir in tofu cloudflare github; do
        tofu -chdir="$dir" init -backend=false -upgrade
      done
    '

# Sygnalの署名付きreleaseとupstream lock由来のpinを照合・更新する
update-sygnal:
    nix shell \
      "git+file://{{ repo_root }}#gh" \
      "git+file://{{ repo_root }}#gnupg" \
      "git+file://{{ repo_root }}#jq" \
      "git+file://{{ repo_root }}#check-sygnal-pins" \
      -c ./scripts/update-sygnal.sh

# Sableの安定releaseへ上流flakeを更新し、配信用サイトまでbuildする
update-web-clients:
    nix shell \
      "git+file://{{ repo_root }}#curl" \
      "git+file://{{ repo_root }}#jq" \
      -c ./scripts/update-web-clients.sh

# flake.lockとkernel configを更新する
update-flake:
    ./scripts/update-flake.sh
