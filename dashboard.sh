#!/usr/bin/env bash
# Opens Grafana on http://localhost:3000 until Ctrl-C, or saves a picture of a period.
# Usage: ./dashboard.sh [FROM TO FILE.png], times like 2026-12-30T07:00:00Z
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh
EDGE="/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe"

if [ $# = 0 ]; then
  echo "http://localhost:3000"
  kc -n monitoring port-forward service/grafana 3000:3000 >/dev/null
  exit
fi
from=$(date -d "$1" +%s)000 to=$(date -d "$2" +%s)000
profile=$(mktemp -d)
kubectl --kubeconfig "$KUBE" -n monitoring port-forward service/grafana 3000:3000 >/dev/null & # not kc, so that $! is kubectl itself
forward=$!
trap 'kill $forward; rm -rf -- "${profile:?}"' EXIT
curl -fsS --retry 20 --retry-delay 1 --retry-all-errors http://localhost:3000/api/health >/dev/null
"$EDGE" --headless=new --disable-gpu --no-first-run --hide-scrollbars --user-data-dir="$(cygpath -w "$profile")" --window-size=1400,1180 \
  --virtual-time-budget=20000 --screenshot="$(cygpath -w "$PWD/$3")" \
  "http://localhost:3000/d/seatops/seatops?kiosk&theme=light&refresh=&from=$from&to=$to" 2>/dev/null
[ -s "$3" ] && echo "saved $3"
