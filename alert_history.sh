#!/usr/bin/env bash
# Asks Prometheus when each alert started and stopped firing. Run it before ./seatops.sh down, which removes that history.
# Usage: ./alert_history.sh FROM FILE, a time like 2026-12-30T06:30:00Z
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh
from=$(date -d "${1:?from when}" +%s)
{
  header "Phase 3 alerts. DEV check, not a final result."
  echo "Times in UTC, 5 s steps. Nobody is notified: the alerts only show on the dashboard and in Prometheus."
  echo
  kc get --raw "/api/v1/namespaces/monitoring/services/prometheus:9090/proxy/api/v1/query_range?query=ALERTS%7Balertstate%3D%22firing%22%7D&start=$from&end=$(date +%s)&step=5" |
    "$(command -v python3 || command -v python)" -c '
import datetime, json, sys
clock = lambda t: datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%H:%M:%S")
periods = []
for series in json.load(sys.stdin)["data"]["result"]:
    name = series["metric"]["alertname"] + " " + series["metric"].get("node", "")
    times = [value[0] for value in series["values"]]
    first = 0
    for i in range(1, len(times) + 1):
        if i == len(times) or times[i] - times[i - 1] > 5:
            periods.append((times[first], times[i - 1], name))
            first = i
for start, end, name in sorted(periods):
    print(f"{clock(start)} to {clock(end)}  {name}")'
} | tr -d '\r' | tee "${2:?name the result file}"
