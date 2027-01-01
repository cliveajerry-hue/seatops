#!/usr/bin/env bash
# Runs load.js against a local server, to check the parts that only show when things go wrong. Needs Docker and python3.
# On Windows: wsl -e ./load_test.sh
set -euo pipefail
cd "$(dirname "$0")"
. ./k6.sh
dir=$(mktemp -d)
trap 'kill $server 2>/dev/null; rm -rf "$dir"' EXIT

# Logs users in. A booking hangs forever on port 1, and gets 201 with the seat as the booking id on port 2.
python3 - "$dir" <<'PY' &
import json, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/bookings" and self.server.hangs:
            time.sleep(600)
        answer = json.dumps({"access_token": "x", "id": body.get("seat_id")}, separators=(",", ":")).encode()
        self.send_response(201 if self.path == "/bookings" else 200)
        self.send_header("Content-Length", str(len(answer)))
        self.end_headers()
        self.wfile.write(answer)
    def log_message(self, *args):
        pass

class Server(ThreadingHTTPServer):
    request_queue_size = 500
    daemon_threads = True

ports = []
for hangs in (True, False):
    server = Server(("127.0.0.1", 0), Handler)
    server.hangs = hangs
    ports.append(str(server.server_port))
    threading.Thread(target=server.serve_forever, daemon=True).start()
open(sys.argv[1] + "/ports", "w").write(" ".join(ports) + "\n")
time.sleep(600)
PY
server=$!
for _ in {1..100}; do [ ! -s "$dir/ports" ] || break; sleep 0.1; done
read -r hanging answering <"$dir/ports"
lines() { awk -F'\t' -v user="$1" -v status="$2" '$1 == user && $4 == status' "$3" | wc -l; } # USER STATUS LOG
same() { [ "$2" = "$3" ] || { echo "$1: expected $3, got $2" >&2; exit 1; }; }

# Both at once. Every booking hangs until the timeout, and still none may be skipped or start late.
# 10 seconds instead of 45 keeps this short. load.js makes the number of users from the timeout.
k6_load "$dir/hang" -e URL="http://127.0.0.1:$hanging" -e TIMEOUT=10 -e SECONDS=15 -e LATE=5 & hang=$!
# Logins get too old 4 seconds in, so the rest must not be sent.
k6_load "$dir/old" -e URL="http://127.0.0.1:$answering" -e SECONDS=6 -e LATE=2 -e MAX_LOGIN_AGE=4 & old=$!
wait "$hang"
wait "$old"

for user in A B C; do same "hanging requests of $user" "$(lines $user 000 "$dir/hang")" 30; done
late=$(awk -F'\t' '$1 == "A" { off = $3 - ($2 - 1) * 500; if (min == "" || off < min) min = off; if (max == "" || off > max) max = off } END { print (max - min > 1000) ? "yes" : "no" }' "$dir/hang")
same "a request started more than a second late" "$late" no
same "no request ended before the timeout" "$(awk -F'\t' '$5 < 9.9' "$dir/hang" | wc -l)" 0
for user in A B C; do same "lines of $user" "$(awk -F'\t' -v user=$user '$1 == user' "$dir/old" | wc -l)" 12; done
[ "$(lines A OLD "$dir/old")" -gt 0 ] || { echo "requests with an old login were sent" >&2; exit 1; }
same "booking ids that are not the seat" "$(awk -F'\t' '$4 == 201 && $6 != $2' "$dir/old" | wc -l)" 0
echo "load_test: ok"
