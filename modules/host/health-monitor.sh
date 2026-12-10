#!/usr/bin/env bash
set -euo pipefail

project=user-1000
default_window_seconds=$((17 * 60))
max_window_seconds=$((24 * 60 * 60))
# Leave a small lag behind now so auditd's INCREMENTAL_ASYNC flush finishes.
window_end=$(($(date +%s) - 5))
cutoff=$((window_end - default_window_seconds))
state_file=${STATE_DIRECTORY:+${STATE_DIRECTORY}/last-check-epoch}
if [[ -n $state_file && -r $state_file ]]; then
  last_check=$(<"$state_file")
  if [[ $last_check =~ ^[0-9]+$ ]] && ((last_check <= window_end)); then
    min_cutoff=$((window_end - max_window_seconds))
    cutoff=$((last_check > min_cutoff ? last_check : min_cutoff))
  fi
fi
since_iso=$(date -u -d "@${cutoff}" +%Y-%m-%dT%H:%M:%SZ)
alerts=()
systemctl_failed_args=(--failed --no-legend --plain --no-pager)

recent_journal() {
  journalctl "$@" --since "@${cutoff}" --until "@${window_end}" \
    --no-pager --quiet --output=short-iso
}

incus_exec() {
  local guest=$1
  shift
  incus exec --project "$project" "$guest" -- "$@"
}

decrypt_secret() {
  SOPS_AGE_KEY_FILE=/var/lib/sops-nix/key.txt sops decrypt \
    --extract "[\"$1\"]" "$HOST_MONITOR_SECRET_FILE"
}

container_states=$(incus list --project "$project" --format csv --columns ns)
while IFS=, read -r guest status; do
  [[ -n $guest ]] || continue
  if [[ $status != RUNNING ]]; then
    alerts+=("container $guest: $status")
    continue
  fi
  if ! incus_exec "$guest" systemctl is-active --quiet systemd-journal-upload.service; then
    alerts+=("guest journal uploader $guest: not active")
  fi
  if guest_failed=$(incus_exec "$guest" systemctl "${systemctl_failed_args[@]}"); then
    if [[ -n $guest_failed ]]; then
      alerts+=("guest failed systemd units ($guest):" "$guest_failed")
    fi
  else
    alerts+=("guest $guest: failed to query systemd failed units")
  fi
done <<<"$container_states"

kernel_events=$(recent_journal --dmesg --boot=all)
kernel_alerts=$(
  grep -Ei \
    '(oom-kill:|(Out of memory|Memory cgroup out of memory): Killed process|Out of memory: .*panic_on_oom)|BTRFS:? (error|critical) \(device |BTRFS warning.*(csum|checksum)|BTRFS.*(csum failed|checksum error|corrupt)|(I/O|critical (medium|target)|timeout|protection|not ready) error, dev |Buffer I/O error on dev|INFO: task .* blocked for more than .* seconds|watchdog: BUG: soft lockup|Watchdog detected hard LOCKUP|rcu: INFO: rcu_.*(detected stalls|self-detected stall)|Kernel panic - not syncing' \
    <<<"$kernel_events" || true
)
if [[ -n $kernel_alerts ]]; then
  alerts+=("kernel events since ${since_iso}:" "$kernel_alerts")
fi

failed_units=$(systemctl "${systemctl_failed_args[@]}")
if [[ -n $failed_units ]]; then
  alerts+=("failed systemd units:" "$failed_units")
fi

# systemctl --failed cannot report this unit's previous failure while it is
# actively running, so check its recent journal entries explicitly.
self_failures=$(
  recent_journal --unit=host-health-monitor.service |
    grep -F 'host-health-monitor.service: Failed with result' || true
)
if [[ -n $self_failures ]]; then
  alerts+=("host-health-monitor failures since ${since_iso}:" "$self_failures")
fi

ssh_logins=$(
  recent_journal --unit=sshd.service |
    grep -E 'Accepted [^ ]+ for ' || true
)
if [[ -n $ssh_logins ]]; then
  alerts+=("SSH logins since ${since_iso}:" "$ssh_logins")
fi

auditd_warnings=$(
  recent_journal --unit=auditd.service |
    grep -Ei 'suspending logging|disk is full|low on disk space|no space left|error writing' || true
)
if [[ -n $auditd_warnings ]]; then
  alerts+=("auditd warnings since ${since_iso}:" "$auditd_warnings")
fi

if ! chronyc -n waitsync 1 1 >/dev/null 2>&1; then
  alerts+=("chrony: not synchronized or remaining correction exceeds 1 second")
fi

audit_logs=()
shopt -s nullglob
rotated_candidates=(/var/log/audit/audit.log.[0-9]*)
shopt -u nullglob
if ((${#rotated_candidates[@]})); then
  # Feed rotated logs oldest-first so events split across rotation stay ordered.
  while IFS= read -r rotated; do
    [[ $rotated =~ \.[0-9]+$ && -r $rotated ]] || continue
    mtime=$(stat -c %Y "$rotated" 2>/dev/null) || continue
    if ((mtime >= cutoff)); then
      audit_logs+=("$rotated")
    fi
  done < <(printf '%s\n' "${rotated_candidates[@]}" | sort -Vr)
fi
if [[ -r /var/log/audit/audit.log ]]; then
  audit_logs+=(/var/log/audit/audit.log)
else
  alerts+=("audit: /var/log/audit/audit.log is missing or unreadable")
fi
if ((${#audit_logs[@]})); then
  audit_alerts=$(LC_ALL=C awk -v cutoff="$cutoff" -v until="$window_end" -f "$AUDIT_ALERTS_AWK" "${audit_logs[@]}")
  if [[ -n $audit_alerts ]]; then
    alerts+=("high-severity audit events since ${since_iso}:" "$audit_alerts")
  fi
fi

if ((${#alerts[@]})); then
  topic=$(decrypt_secret ntfy_topic)
  printf -v message '%s\n' "${alerts[@]}"
  notify-ntfy \
    --topic-file <(printf '%s\n' "$topic") \
    --title "Host health warning: $(hostname --short)" \
    -- "$message"
fi

# Update only after alert delivery succeeds so ntfy outages do not drop events.
if [[ -n $state_file && -d $STATE_DIRECTORY ]]; then
  state_tmp=$(mktemp "${STATE_DIRECTORY}/last-check-epoch.XXXXXX")
  printf '%s\n' "$window_end" >"$state_tmp"
  mv "$state_tmp" "$state_file"
fi

if grep -q '^healthchecks_ping_url:' "$HOST_MONITOR_SECRET_FILE"; then
  healthchecks_ping_url=$(decrypt_secret healthchecks_ping_url)
  printf 'url = "%s"\n' "$healthchecks_ping_url" |
    curl --silent --show-error --fail --output /dev/null \
      --config - \
      --connect-timeout 10 --max-time 15 \
      --retry 3 --retry-delay 5 --retry-max-time 60 --retry-all-errors
fi
