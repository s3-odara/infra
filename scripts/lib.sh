# Shared helpers for repository scripts. Source this file; do not execute it.
# shellcheck shell=bash

# shellcheck disable=SC2034 # Used by callers that source this library.
INFRA_ADMIN_PGP_FINGERPRINT=B3531E573A6676E8A92060B3879D4D00108D4015

INFRA_SSH_BASE_OPTIONS=(
  -o ConnectTimeout=15
  -o StrictHostKeyChecking=yes
  -o UpdateHostKeys=no
)

infra_is_dns_label() {
  [[ $1 =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] && ((${#1} <= 63))
}

infra_init_ssh_control_options() {
  local control_path=$1
  local persist=${2:-60s}
  # shellcheck disable=SC2034 # Returned via global array for callers.
  ssh_options=(
    -o BatchMode=yes
    "${INFRA_SSH_BASE_OPTIONS[@]}"
    -o ControlMaster=auto
    -o "ControlPersist=$persist"
    -o "ControlPath=$control_path"
  )
}

infra_prefetch_github_main() {
  local source_info
  source_info=$(nix flake prefetch --refresh --json github:s3-odara/infra/main) || return 1
  # shellcheck disable=SC2034 # Returned via globals for callers.
  main_commit=$(jq -er '.locked.rev | select(type == "string")' <<<"$source_info") || return 1
  # shellcheck disable=SC2034
  main_source=$(jq -er '.storePath | select(type == "string")' <<<"$source_info") || return 1
  if [[ ! $main_commit =~ ^[0-9a-f]{40}$ ]]; then
    echo "could not resolve GitHub main commit" >&2
    return 1
  fi
  if [[ $main_source != /nix/store/* || ! -d $main_source ]]; then
    echo "GitHub main snapshot path is invalid" >&2
    return 1
  fi
}
