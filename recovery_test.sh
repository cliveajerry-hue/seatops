#!/usr/bin/env bash
# Checks recovery.awk against made-up logs, and probe.sh against a local server that hangs.
set -euo pipefail
cd "$(dirname "$0")"

# Makes a log from a string with one letter per request: g is good, t a timeout, e an error page.
log() {
  local s=$1 i status rc
  for ((i = 0; i < ${#s}; i++)); do
    case ${s:i:1} in g) status=200 rc=0 ;; t) status=000 rc=28 ;; e) status=404 rc=0 ;; esac
    printf '%s\t%s\t%s\t0.1\t%s\tx\n' "$i" $((1000000 + i * 1000)) "$status" "$rc"
  done
}
g29=ggggggggggggggggggggggggggggg
expect() { grep -qxF "$2" <<<"$1" || { printf 'expected "%s" in:\n%s\n' "$2" "$1" >&2; exit 1; }; }

out=$(log "ggg${g29}g" | awk -f recovery.awk)
expect "$out" "failed: 0, of which timeouts: 0"
expect "$out" "recovery: not needed, nothing failed"

# 29 good requests are not enough, so the clock runs on to the good run after the second failure.
out=$(log "ggt${g29}e${g29}gt" | awk -f recovery.awk)
expect "$out" "failed: 3, of which timeouts: 2"
expect "$out" "recovery: 31.0 s"
expect "$out" "failed after that recovery: 1"

out=$(log "gt$g29" | awk -f recovery.awk)
expect "$out" "recovery: NOT RECOVERED, no 30 good requests in a row"

if log ggg | sed 2d | awk -f recovery.awk >/dev/null; then echo "a missing request was not noticed" >&2; exit 1; fi

# The server accepts connections and never answers, so every request takes the full 5 seconds.
dir=$(mktemp -d)
"$(command -v python3 || command -v python)" -c '
import socket, time
s = socket.create_server(("127.0.0.1", 0), backlog=50)
print(s.getsockname()[1], flush=True)
time.sleep(60)' >"$dir/port" &
server=$!
trap 'kill $server 2>/dev/null; rm -rf "$dir"' EXIT
for _ in {1..100}; do [ ! -s "$dir/port" ] || break; sleep 0.1; done
[ -s "$dir/port" ] || { echo "the test server did not start" >&2; exit 1; }
(sleep 8; touch "$dir/log.stop") &
./probe.sh "http://127.0.0.1:$(tr -d '\r' <"$dir/port")/" "$dir/log"
out=$(awk -f recovery.awk "$dir/log")
sent=$(wc -l <"$dir/log")
[ "$sent" -ge 7 ] || { echo "slow requests delayed the next ones: $sent sent in 8 s" >&2; exit 1; }
expect "$out" "failed: $sent, of which timeouts: $sent"

echo "recovery_test: ok"
