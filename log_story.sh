#!/usr/bin/env bash
# Saves what the database, its operator and LastSeat logged between two times, without addresses, ids or e-mails.
# LastSeat's errors are counted per second. Run it before ./seatops.sh down, which deletes the logs.
# Usage: ./log_story.sh 2026-12-30T09:12:36 2026-12-30T09:13:45 FILE
set -euo pipefail
cd "$(dirname "$0")"
[ $# = 3 ] || { echo "Usage: ./log_story.sh FROM TO FILE"; exit 1; }
. ./results.sh
logs() { kc -n "$1" logs "$2" --timestamps "${@:3}" 2>/dev/null | sed "s#^#${2#pod/} #" || true; } # NAMESPACE POD [OPTIONS]
{
  header "Phase 3 logs from $1 to $2 UTC. DEV check, not a final result."
  {
    for pod in $(kc -n lastseat get pods -l cnpg.io/cluster=db -o name); do
      logs lastseat "$pod" -c postgres --previous
      logs lastseat "$pod" -c postgres
    done
    for pod in $(kc -n cnpg-system get pods -o name); do logs cnpg-system "$pod"; done
    for pod in $(kc -n lastseat get pods -o name | grep pod/app-); do logs lastseat "$pod"; done
  } | "$(command -v python3 || command -v python)" -c '
import collections, json, re, sys
start, end = sys.argv[1:]
mask = lambda text: re.sub(r"[\w.+-]+@[\w.-]+", "EMAIL", re.sub(r"\b(\d{1,3}\.){3}\d{1,3}\b", "ADDRESS", re.sub(r"[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}", "ID", text)))
story, errors = [], collections.Counter()
for line in sys.stdin:
    pod, time, text = (line.rstrip("\n").split(" ", 2) + ["", ""])[:3]
    if not start <= time <= end:
        continue
    if pod.startswith("app-"):
        name = re.match(r"([\w.]*(?:Error|Exception))\b", text)
        if name:
            errors[time[11:19], name[1]] += 1
        continue
    try:
        entry = json.loads(text)
    except ValueError:
        continue
    record = entry.get("record") or {}
    text = record.get("message") or " ".join(str(entry[k]) for k in ("msg", "err", "error") if entry.get(k))
    if record or entry.get("level") != "info" or re.search("lease|postmaster|failover|Quorum|readiness", text):
        story.append((time[11:23], pod, mask(text).split("\n")[0][:200]))
print("== database and operator")
last = None
for time, pod, text in sorted(story):
    if (pod, text) != last:
        print(time, pod, text)
    last = pod, text
print("\n== errors that LastSeat logged, per second (one request can log more than one)")
for (time, name), count in sorted(errors.items()):
    print(time, name, count)' "$1" "$2"
} | tr -d '\r' | tee "$3"
