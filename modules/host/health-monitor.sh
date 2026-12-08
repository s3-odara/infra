#!/usr/bin/env bash
set -euo pipefail

project=user-1000
window_minutes=17
alerts=()
systemctl_failed_args=(--failed --no-legend --plain --no-pager)

recent_journal() {
  journalctl "$@" --since "${window_minutes} minutes ago" \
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

curl_retry() {
  curl --silent --show-error --fail --output /dev/null \
    --connect-timeout 5 --max-time 15 \
    --retry 3 --retry-delay 5 --retry-max-time 60 --retry-all-errors \
    "$@"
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
    '(oom-kill:|(Out of memory|Memory cgroup out of memory): Killed process|Out of memory: .*panic_on_oom)|BTRFS(:| ) (error|critical) \(device |BTRFS.*(csum|checksum|corrupt)|(I/O|critical (medium|target)|timeout|protection|not ready) error, dev |Buffer I/O error on dev|INFO: task .* blocked for more than .* seconds|watchdog: BUG: soft lockup|Watchdog detected hard LOCKUP|rcu: INFO: rcu_.*(detected stalls|self-detected stall)|Kernel panic - not syncing' \
    <<<"$kernel_events" || true
)
if [[ -n $kernel_alerts ]]; then
  alerts+=("kernel events from the last ${window_minutes} minutes:" "$kernel_alerts")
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
  alerts+=("host-health-monitor failures from the last ${window_minutes} minutes:" "$self_failures")
fi

ssh_logins=$(
  recent_journal --unit=sshd.service |
    grep -E 'Accepted [^ ]+ for ' || true
)
if [[ -n $ssh_logins ]]; then
  alerts+=("SSH logins from the last ${window_minutes} minutes:" "$ssh_logins")
fi

auditd_warnings=$(
  recent_journal --unit=auditd.service |
    grep -Ei 'suspending logging|disk is full|low on disk space|no space left|error writing' || true
)
if [[ -n $auditd_warnings ]]; then
  alerts+=("auditd warnings from the last ${window_minutes} minutes:" "$auditd_warnings")
fi

if ! chronyc -n waitsync 1 1 >/dev/null 2>&1; then
  alerts+=("chrony: not synchronized or remaining correction exceeds 1 second")
fi

audit_cutoff=$(($(date +%s) - window_minutes * 60))
audit_logs=()
shopt -s nullglob
for rotated in /var/log/audit/audit.log.[0-9]*; do
  [[ -r $rotated ]] || continue
  mtime=$(stat -c %Y "$rotated" 2>/dev/null) || continue
  if ((mtime >= audit_cutoff)); then
    audit_logs+=("$rotated")
  fi
done
shopt -u nullglob
if [[ -r /var/log/audit/audit.log ]]; then
  audit_logs+=(/var/log/audit/audit.log)
else
  alerts+=("audit: /var/log/audit/audit.log is missing or unreadable")
fi
if ((${#audit_logs[@]})); then
  audit_alerts=$(awk -v cutoff="$audit_cutoff" -f "$AUDIT_ALERTS_AWK" "${audit_logs[@]}")
  if [[ -n $audit_alerts ]]; then
    alerts+=("high-severity audit events from the last ${window_minutes} minutes:" "$audit_alerts")
  fi
fi

if ((${#alerts[@]})); then
  topic=$(decrypt_secret ntfy_topic)
  printf -v message '%s\n' "${alerts[@]}"

  curl_retry \
    --header "Title: Host health warning: $(hostname --short)" \
    --header "Priority: 5" \
    --header "Tags: warning" \
    --data-binary "$message" \
    "https://ntfy.sh/$topic"
fi

if grep -q '^healthchecks_ping_url:' "$HOST_MONITOR_SECRET_FILE"; then
  healthchecks_ping_url=$(decrypt_secret healthchecks_ping_url)
  curl_retry "$healthchecks_ping_url"
fi
