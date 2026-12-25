#!/usr/bin/env bash
set -euo pipefail

topic_file=""
title=""
priority="5"
tags="warning"

while (($# > 0)); do
  case "$1" in
  --topic-file)
    topic_file=${2:?missing value for --topic-file}
    shift 2
    ;;
  --title)
    title=${2:?missing value for --title}
    shift 2
    ;;
  --priority)
    priority=${2:?missing value for --priority}
    shift 2
    ;;
  --tags)
    tags=${2:?missing value for --tags}
    shift 2
    ;;
  --)
    shift
    break
    ;;
  -*)
    echo "notify-ntfy: unknown option: $1" >&2
    exit 2
    ;;
  *)
    break
    ;;
  esac
done

if [[ -z $topic_file || $# -ne 1 ]]; then
  echo "Usage: notify-ntfy --topic-file PATH [--title TITLE] [--priority N] [--tags TAGS] MESSAGE" >&2
  exit 2
fi

message=$1
topic=""
IFS= read -r topic <"$topic_file" || [[ -n $topic ]]
topic=${topic%$'\r'}
if [[ ! $topic =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "notify-ntfy: invalid ntfy topic" >&2
  exit 1
fi

headers=(
  --header "Priority: $priority"
  --header "Tags: $tags"
)
if [[ -n $title ]]; then
  headers+=(--header "Title: $title")
fi

# Keep the secret URL out of execve audit logs, avoid curl interpreting a
# leading '@' in the message body as a file path, and avoid ntfy.sh's
# per-/64 IPv6 rate limit on shared VPS subnets.
printf '%s' "$message" |
  curl --ipv4 --silent --show-error --fail --output /dev/null \
    --config <(printf 'url = "https://ntfy.sh/%s"\n' "$topic") \
    --connect-timeout 10 --max-time 15 \
    --retry 3 --retry-delay 5 --retry-max-time 60 --retry-all-errors \
    "${headers[@]}" \
    --data-binary @-
