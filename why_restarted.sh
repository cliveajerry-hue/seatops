#!/usr/bin/env bash
# Prints why a database process on the running cluster ended, in its own words. Nothing if none restarted.
# Usage: ./why_restarted.sh [FILE]
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh
words='step down|connectivity issue|renew lease|lease object|replication timeout|received fast shutdown|database system is'
{
  [ $# = 0 ] || header "Phase 3: why the main database process ended in $(kc get namespace lastseat -o 'jsonpath={.metadata.labels.setup}'). DEV check, not a final result."
  for pod in $(kc -n lastseat get pods -l cnpg.io/cluster=db -o 'jsonpath={range .items[?(@.status.containerStatuses[0].restartCount>0)]}{.metadata.name}{"\n"}{end}'); do
    echo "$pod on $(kc -n lastseat get pod "$pod" -o 'jsonpath={.spec.nodeName}') restarted. What it logged before that:"
    kc -n lastseat logs "$pod" -c postgres --previous | "$(command -v python3 || command -v python)" -c '
import json, re, sys
words, last, lines = re.compile(sys.argv[1]), None, []
for line in sys.stdin:
    try:
        entry = json.loads(line)
    except ValueError:
        continue
    text = (entry.get("record") or {}).get("message") or " ".join(str(entry[k]) for k in ("msg", "err", "error") if entry.get(k))
    text = re.sub(r"\b(\d{1,3}\.){3}\d{1,3}\b", "ADDRESS", text)
    if words.search(text) and text != last:
        lines.append("  " + entry["ts"][11:19] + " " + text[:200])
        last = text
print("\n".join(lines[-12:]))' "$words"
  done
} | tr -d '\r' | { if [ $# = 0 ]; then cat; else tee "$1"; fi; }
