#!/usr/bin/env bash
# Starts one request per second on a fixed clock until LOG.stop exists.
# Every request is its own curl: a new connection, 5 seconds at most. A slow one does not delay the next.
# Usage: ./probe.sh URL LOG
# Log columns: number, start (ms since 1970), HTTP status, seconds, curl exit code, node that answered
set -euo pipefail
url=$1 log=$2

now_ms() { local us=${EPOCHREALTIME//[.,]/}; echo "${us:0:-3}"; }

request() { # NUMBER
  local began out rc=0 status seconds node=-
  began=$(now_ms)
  out=$(curl -4 -s -m 5 -w '\n%{http_code} %{time_total}' "$url") || rc=$?
  read -r status seconds <<<"${out##*$'\n'}"
  if [[ $out =~ Name:\ ([a-z0-9-]+) ]]; then node=${BASH_REMATCH[1]}; fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$began" "$status" "$seconds" "$rc" "$node" >>"$log"
}

: >"$log"
rm -f "$log.stop"
start=$(now_ms)
for ((i = 0; ; i++)); do
  wait_ms=$((start + i * 1000 - $(now_ms)))
  if ((wait_ms > 0)); then sleep "$((wait_ms / 1000)).$(printf %03d $((wait_ms % 1000)))"; fi
  [ ! -e "$log.stop" ] || break
  request "$i" &
done
wait
rm -f "$log.stop"
sort -n -o "$log" "$log" # slow requests finish out of order
