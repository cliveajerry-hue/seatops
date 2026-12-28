#!/usr/bin/env bash
# Cuts the power of one node at a time while the laptop sends one request per second.
# Writes results/phase1-node-test.txt and a raw log per node. A DEV check, not a final result.
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh
out=results/phase1-node-test.txt
stamp() { date -u +%H:%M:%SZ; }

# Every node Ready and voting in etcd, and Traefik and the page running on all 3.
healthy() {
  [ "$(kc get nodes -o 'jsonpath={range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{.status.conditions[?(@.type=="EtcdIsVoter")].status}{" "}{end}')" = "TrueTrue TrueTrue TrueTrue " ] &&
    [ "$(kc -n kube-system get daemonset traefik -o 'jsonpath={.status.numberReady}')" = 3 ] &&
    [ "$(kc -n web get daemonset page -o 'jsonpath={.status.numberReady}')" = 3 ]
}
wait_healthy() {
  local tries=100
  until healthy 2>/dev/null; do
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || { echo "BAD RUN: the cluster is not healthy"; kc get nodes; return 1; }
    sleep 3
  done
}

test_node() { # NODE
  local vm=seatops-$1 log=results/phase1-node-test-$1.tsv probe
  echo
  echo "== $vm"
  wait_healthy
  ./probe.sh "https://$HOST/" "$log" &
  probe=$!
  trap 'touch "$log.stop"' RETURN
  sleep 20
  echo "$(stamp) power off asked"
  az vm stop -g seatops-rg -n "$vm" --skip-shutdown -o none
  echo "$(stamp) Azure says it is off"
  sleep 75 # long enough for 30 good requests in a row and for Kubernetes to notice
  echo "$(stamp) nodes: $(kc get nodes --no-headers | awk '{printf "%s %s, ", $1, $2}' | sed 's/, $//')"
  az vm start -g seatops-rg -n "$vm" -o none
  echo "$(stamp) Azure says it is on"
  sleep 15
  wait_healthy
  echo "$(stamp) all 3 nodes Ready and voting in etcd, Traefik and page back on all 3"
  sleep 35 # shows whether the returning node causes failures
  touch "$log.stop"
  wait "$probe"
  awk -f recovery.awk "$log"
}

{
  header "Phase 1 node test. DEV check, not a final result."
  echo "Load: one request per second from the laptop on a fixed clock, new connection each, 5 s timeout"
  echo "Power off: az vm stop --skip-shutdown, which gives the node no warning"
  echo "Recovery: from the first failed request to the start of 30 good requests in a row"
  for n in 1 2 3; do test_node "$n"; done
} | tee "$out"
