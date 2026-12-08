#!/usr/bin/env bash
set -euo pipefail

project=user-1000
window_minutes=17
alerts=()

container_states=$(incus list --project "$project" --format csv --columns ns)
while IFS=, read -r name status; do
  [[ -n $name ]] || continue
  [[ $status == RUNNING ]] || alerts+=("container $name: $status")
done <<<"$container_states"

kernel_events=$(journalctl --dmesg --boot=all --since "${window_minutes} minutes ago" --no-pager --quiet --output=short-iso)
kernel_alerts=$(
  grep -Ei \
    '(oom-kill:|(Out of memory|Memory cgroup out of memory): Killed process|Out of memory: .*panic_on_oom)|BTRFS(:| ) (error|critical) \(device |BTRFS.*(csum|checksum|corrupt)|(I/O|critical (medium|target)|timeout|protection|not ready) error, dev |Buffer I/O error on dev|INFO: task .* blocked for more than .* seconds|watchdog: BUG: soft lockup|Watchdog detected hard LOCKUP|rcu: INFO: rcu_.*(detected stalls|self-detected stall)|Kernel panic - not syncing' \
    <<<"$kernel_events" || true
)
if [[ -n $kernel_alerts ]]; then
  alerts+=("kernel events from the last ${window_minutes} minutes:" "$kernel_alerts")
fi

failed_units=$(systemctl --failed --no-legend --plain --no-pager)
if [[ -n $failed_units ]]; then
  alerts+=("failed systemd units:" "$failed_units")
fi

# systemctl --failed cannot report this unit's previous failure while it is
# actively running, so check its recent journal entries explicitly.
self_failures=$(
  journalctl --unit=host-health-monitor.service --since "${window_minutes} minutes ago" \
    --no-pager --quiet --output=short-iso |
    grep -F 'host-health-monitor.service: Failed with result' || true
)
if [[ -n $self_failures ]]; then
  alerts+=("host-health-monitor failures from the last ${window_minutes} minutes:" "$self_failures")
fi

while IFS= read -r guest; do
  [[ -n $guest ]] || continue
  if ! incus exec --project "$project" "$guest" -- \
    systemctl is-active --quiet systemd-journal-upload.service; then
    alerts+=("guest journal uploader $guest: not active")
  fi
done < <(incus list --project "$project" --format csv --columns n)

if ! chronyc -n waitsync 1 1 >/dev/null 2>&1; then
  alerts+=("chrony: not synchronized or remaining correction exceeds 1 second")
fi

audit_cutoff=$(($(date +%s) - window_minutes * 60))
audit_logs=()
if [[ -r /var/log/audit/audit.log.1 ]] && (($(stat -c %Y /var/log/audit/audit.log.1) >= audit_cutoff)); then
  audit_logs+=(/var/log/audit/audit.log.1)
fi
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

((${#alerts[@]})) || exit 0

topic=$(SOPS_AGE_KEY_FILE=/var/lib/sops-nix/key.txt sops decrypt \
  --extract '["ntfy_topic"]' "$HOST_MONITOR_SECRET_FILE")
printf -v message '%s\n' "${alerts[@]}"

curl --silent --show-error --fail --output /dev/null \
  --connect-timeout 5 --max-time 15 \
  --retry 3 --retry-delay 5 --retry-max-time 60 --retry-all-errors \
  --header "Title: Host health warning: $(hostname --short)" \
  --header "Priority: 5" \
  --header "Tags: warning" \
  --data-binary "$message" \
  "https://ntfy.sh/$topic"
