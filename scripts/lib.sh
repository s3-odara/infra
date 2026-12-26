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

infra_make_secret_tmpdir() {
  local prefix=${1:-infra-secret}
  if [[ -d /dev/shm && -w /dev/shm ]]; then
    mktemp -d "/dev/shm/${prefix}.XXXXXXXX"
  else
    mktemp -d -t "${prefix}.XXXXXXXX"
  fi
}

infra_decrypt_age_identity() {
  local encrypted_identity=$1
  local destination=$2
  local repo_root=${3:-}

  (
    umask 077
    local -a runner=()
    if [[ ${INFRA_SECRETS_TOOLS:-} != 1 ]]; then
      [[ -n $repo_root ]] || exit 1
      runner=(nix shell "git+file://$repo_root#sops" -c)
    fi
    "${runner[@]}" sops decrypt --input-type json --output-type binary \
      --output "$destination" "$encrypted_identity" || exit 1
    [[ -s $destination ]] || exit 1
    chmod 600 "$destination"
  )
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

infra_fail() {
  local name=${INFRA_SCRIPT_NAME:-${0##*/}}
  echo "${name%.sh}: $*" >&2
  exit 1
}

infra_log() {
  printf '\n==> %s\n' "$*"
}

infra_require_no_args() {
  (($# == 0)) && return 0
  if (($# == 1)) && [[ $1 == -h || $1 == --help ]]; then
    if declare -F usage >/dev/null; then
      usage
    else
      printf 'Usage: %s (takes no arguments)\n' "${0##*/}"
    fi
    exit 0
  fi
  if declare -F usage >/dev/null; then
    usage >&2
  fi
  infra_fail "this command takes no arguments"
}

infra_require_non_root() {
  ((EUID != 0)) || infra_fail "refusing to run as root"
}

infra_require_clean_repo() {
  local root=$1 status
  [[ -f "$root/flake.nix" ]] || infra_fail "flake.nix not found in repository root: $root"
  status=$(git -C "$root" status --porcelain --untracked-files=no) ||
    infra_fail "could not inspect git status in $root"
  [[ -z $status ]] || infra_fail "tracked changes must be committed or stashed first"
}

infra_init_updater() {
  local root=$1
  shift
  infra_require_no_args "$@"
  infra_require_non_root
  infra_require_clean_repo "$root"
}

infra_atomic_replace() {
  local target=$1
  shift
  local temporary
  temporary=$(mktemp "${target}.update.XXXXXX")
  if ! "$@" <"$target" >"$temporary"; then
    rm -f -- "$temporary"
    return 1
  fi
  if ! chmod --reference="$target" "$temporary" || ! mv -- "$temporary" "$target"; then
    rm -f -- "$temporary"
    return 1
  fi
}

infra_nix_fod_hash() {
  local description=$1
  shift
  local build_output hash
  if build_output=$(nix build --no-link "$@" 2>&1); then
    infra_fail "placeholder $description was unexpectedly accepted"
  fi

  hash=$(printf '%s\n' "$build_output" |
    sed -n 's/^[[:space:]]*got:[[:space:]]*\(sha256-[A-Za-z0-9+\/=]*\).*$/\1/p' |
    tail -n 1)
  if [[ -z $hash ]]; then
    printf '%s\n' "$build_output" >&2
    infra_fail "could not determine $description"
  fi
  printf '%s\n' "$hash"
}

infra_nix_fod_attr_hash() {
  local description=$1 root=$2 attr=$3
  infra_nix_fod_hash "$description" --impure --expr \
    "(builtins.getFlake \"git+file://$root\").packages.\${builtins.currentSystem}.$attr.overrideAttrs { outputHash = \"\"; outputHashAlgo = \"sha256\"; }"
}
