# Runs load.js in the k6 image. Source it from the repo root. On Windows, Docker is inside WSL.
# shellcheck shell=bash
K6_IMAGE=grafana/k6:2.4.0@sha256:d41bb79cd8de5a7ad619b53570e3712633e8bff0937010a5c6c57a4747e7a276
if command -v docker >/dev/null; then in_wsl() { "$@"; }; else in_wsl() { wsl -e "$@"; }; fi

k6_load() { # LOG [-e NAME=VALUE ...]. Prints k6's own messages if it fails
  local log=$1
  shift
  in_wsl docker run --rm -i --label seatops-load --network host "$K6_IMAGE" run --quiet --no-usage-report --summary-mode disabled \
    --console-output /dev/stdout --log-format raw "$@" - <load.js >"$log" 2>"$log.k6" || { tail -5 "$log.k6" >&2; return 1; }
  if grep -i 'insufficient VUs' "$log.k6" >&2; then return 1; fi # k6 skipped seats
  rm -f "$log.k6"
}
k6_stop() { in_wsl sh -c 'docker ps -q --filter label=seatops-load | xargs -r docker kill' </dev/null >/dev/null; }
