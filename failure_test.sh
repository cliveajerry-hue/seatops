#!/usr/bin/env bash
# Runs the failure tests in one setup while k6 books seats, compares every answer with the database, and prints a table.
# Usage: ./failure_test.sh basic|hardened [TEST ...]
#   none        nothing fails. It must show zero failed requests
#   app-crash   SIGKILL to the app process on node 2. It restarts on the same node
#   db-crash    SIGKILL to the main database process on node 1. It restarts on the same node
#   app-node    power off node 2, which has an app pod but not the main database
#   db-node     power off node 1, which has the main database
# Without a TEST it runs all of them in this order, about 80 minutes. Writes results/phase3-SETUP-TEST-RUN.txt and .tsv.
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh
. ./k6.sh

LATE=120          # user C asks this many seconds after A and B
BEFORE=60         # seconds of load before the failure
OFF=480           # seconds a node stays off, the same in both setups
CRASH_SECONDS=240 # how long A and B book in the tests without a power off
NODE_SECONDS=690  # the same with a power off. With LATE it must stay under the 14 minutes a login may be old
SEATS=2000
MIN_CREDITS=10

usage() { sed -n '3,9s/^# \{0,1\}//p' "$0"; exit 1; }
setup=${1:-}
[[ $setup =~ ^(basic|hardened)$ ]] || usage
shift
[ $# -gt 0 ] || set -- none app-crash db-crash app-node db-node
for t; do [[ $t =~ ^(none|app-crash|db-crash|app-node|db-node)$ ]] || usage; done
((NODE_SECONDS + LATE < 14 * 60)) || { echo "Stopped: the longest test needs logins older than 14 minutes" >&2; exit 1; }
if [ "$setup" = basic ]; then copies=1 standbys=0 app_nodes="seatops-2"; else copies=3 standbys=2 app_nodes="seatops-1 seatops-2 seatops-3"; fi

work=$(mktemp -d) # every test gets its own folder $tmp in here
tmp=$work
trap 'touch "$tmp/stop" "$tmp/internet.stop"; k6_stop; wait; rm -rf -- "${work:?}"' EXIT

now_ms() { local us=${EPOCHREALTIME//[.,]/}; echo "${us:0:-3}"; }
bad() { echo "BAD RUN: $1"; touch "$tmp/bad"; }
is() { # WHAT ACTUAL EXPECTED
  if [ "$2" = "$3" ]; then echo "$1: $2"; else bad "$1: $2, expected $3"; fi
}

# k6 runs in WSL, which has its own clock. Prints how many ms that clock is ahead, from the fastest of 5 tries.
k6_clock() {
  local before after there best=999999 offset=0
  for _ in 1 2 3 4 5; do
    before=$(now_ms)
    there=$(in_wsl date +%s%3N </dev/null | tr -d '\r')
    after=$(now_ms)
    if ((after - before < best)); then best=$((after - before)) offset=$((there - (before + after) / 2)); fi
  done
  echo "$offset"
}

controller_leader() { kc -n kube-system get lease kube-controller-manager -o 'jsonpath={.spec.holderIdentity}' | cut -d_ -f1; }

# The Kubernetes controller that notices dead nodes runs on one node. Always node 1 here, so its place cannot differ between runs.
leader_to_node_1() {
  local tries=8 leader
  until leader=$(controller_leader); [ "$leader" = seatops-1 ]; do
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || return 1
    ./seatops.sh ssh "${leader#seatops-}" sudo systemctl restart k3s
    sleep 20
    wait_healthy
  done
}

# Prints etcd's own health answer, and whether this node leads etcd.
etcd_state() {
  # shellcheck disable=SC2016 # expands on the node
  ./seatops.sh ssh "$1" 'sudo bash -c '\''
    tls=/var/lib/rancher/k3s/server/tls/etcd
    health=$(curl -sS --cacert $tls/server-ca.crt --cert $tls/client.crt --key $tls/client.key https://127.0.0.1:2382/health)
    grep -q "\"health\":\"true\"" <<<"$health" && ok=healthy || ok=UNHEALTHY
    curl -s http://127.0.0.1:2381/metrics | grep "^etcd_server_is_leader 1" >/dev/null && ok="$ok leader"
    echo "$(hostname) $ok"
  '\'''
}

cpu_credits() { # NODE
  local left
  left=$(az monitor metrics list -g seatops-rg --resource "seatops-$1" --resource-type Microsoft.Compute/virtualMachines \
    --metric "CPU Credits Remaining" --interval PT1M --offset 30m \
    --query 'value[0].timeseries[0].data[?average!=null] | [-1].average' -o tsv | tr -d '\r')
  echo "seatops-$1 ${left:-unknown}"
}
check_credits() {
  local credits
  credits=$(each_node cpu_credits)
  echo "CPU credits left: $(paste -sd, <<<"$credits" | sed 's/,/, /g')"
  awk -v min="$MIN_CREDITS" '$2 !~ /^[0-9.]+$/ || $2 < min { low = 1 } END { exit low }' <<<"$credits" ||
    bad "a node has fewer than $MIN_CREDITS CPU credits, or the number is missing"
}

where() { kc -n "$1" get pods -l "$2" -o 'jsonpath={range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort | paste -sd ' '; } # NAMESPACE LABEL
in_sync() { db "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming' AND sync_state = 'quorum' AND replay_lsn = pg_current_wal_lsn()"; }
copies_ready() { kc -n lastseat get cluster db -o 'jsonpath={.status.readyInstances}'; }

checks() {
  local etcd operator
  echo "== checks before the load"
  if healthy; then echo "nodes: 3 Ready and voting in etcd, Traefik and page on all 3"; else bad "the cluster is not healthy"; fi
  etcd=$(each_node etcd_state)
  is "etcd healthy on" "$(grep -c ' healthy' <<<"$etcd") nodes" "3 nodes"
  is "setup" "$(kc get namespace lastseat -o 'jsonpath={.metadata.labels.setup}')" "$setup"
  is "DNS copies ready" "$(kc -n kube-system get deployment coredns -o 'jsonpath={.status.readyReplicas}')" 3
  is "database operators ready" "$(kc -n cnpg-system get deployment cloudnative-pg -o 'jsonpath={.status.readyReplicas}')" 3
  is "database copies ready" "$(copies_ready)" "$copies"
  for _ in {1..20}; do [ "$(in_sync)" != "$standbys" ] || break; sleep 2; done
  is "standbys with everything the main copy has" "$(in_sync)" "$standbys"
  is "main database on" "$(where lastseat cnpg.io/instanceRole=primary)" seatops-1
  is "app on" "$(where lastseat app=lastseat)" "$app_nodes"
  is "Redis on" "$(where lastseat app=redis)" seatops-3
  is "Prometheus and Grafana on" "$(where monitoring 'app in (prometheus,grafana)')" "seatops-3 seatops-3"
  is "test data" "$(db "SELECT (SELECT count(*) FROM users) || ' users, ' || (SELECT count(*) FROM bookings) || ' bookings, free seats ' || min(id) || ' to ' || max(id) || ', ' || count(*) FROM seats WHERE NOT taken AND held_by IS NULL")" \
    "0 users, 0 bookings, free seats 1 to $SEATS, $SEATS"
  is "Kubernetes controller leader" "$(controller_leader)" seatops-1
  operator=$(kc -n cnpg-system get lease -o 'jsonpath={.items[0].spec.holderIdentity}' | cut -d_ -f1)
  echo "not controlled: etcd leader $(awk '/leader/ {print $1}' <<<"$etcd"), database operator leader $(kc -n cnpg-system get pod "$operator" -o 'jsonpath={.spec.nodeName}')"
  check_credits
}

# Prints every change in the cluster until the stop file exists. Only a story next to the results, never a source for them.
watch_cluster() {
  local name line
  local -A last
  k() { kc --request-timeout=5s "$@"; }
  while [ ! -e "$tmp/stop" ]; do
    {
      echo "nodes not ready|$(k get nodes -o 'jsonpath={range .items[*]}{.metadata.name}{"="}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | sed -n 's/=[^T].*//p' | paste -sd ' ')" &
      echo "app ready on|$(k -n lastseat get pods -l app=lastseat -o 'jsonpath={range .items[*]}{.spec.nodeName}{"="}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | sed -n 's/=True//p' | sort | paste -sd ' ')" &
      echo "main database|$(k -n lastseat get cluster db -o 'jsonpath={.status.currentPrimary}, {.status.readyInstances} ready, {.status.phase}')" &
      echo "alerts firing|$(k get --raw '/api/v1/namespaces/monitoring/services/prometheus:9090/proxy/api/v1/query?query=ALERTS%7Balertstate%3D%22firing%22%7D' | grep -o '"alertname":"[^"]*"' | cut -d'"' -f4 | sort -u | paste -sd ' ')" &
      wait
    } 2>/dev/null >"$tmp/state"
    while IFS='|' read -r name line; do
      [ "${last[$name]-unset}" = "$line" ] || echo "$(stamp) $name: ${line:-none}"
      last[$name]=$line
    done <"$tmp/state"
    sleep 2
  done
}

until_ms() { # sleeps until this time on the laptop's clock
  local left=$(($1 - $(now_ms)))
  ((left <= 0)) || sleep "$((left / 1000)).$(printf %03d $((left % 1000)))"
}

crash() { # NODE CONTAINER. The kernel ends the process at once, and Kubernetes only finds out afterwards
  # shellcheck disable=SC2016 # expands on the node
  ./seatops.sh ssh "$1" 'set -e
    id=$(sudo k3s crictl ps -q --label io.kubernetes.pod.namespace=lastseat --label io.kubernetes.container.name='"$2"')
    pid=$(sudo k3s crictl inspect -o go-template --template "{{.info.pid}}" "$id")
    sudo kill -9 "$pid"
    echo "killed the main process of container '"$2"' on $(hostname)"'
}
restarts() { # NODE LABEL. Prints how often the container restarted and how it ended the last time
  kc -n lastseat get pods -l "$2" --field-selector "spec.nodeName=seatops-$1" \
    -o 'jsonpath={.items[0].status.containerStatuses[0].restartCount} {.items[0].status.containerStatuses[0].lastState.terminated.exitCode}'
}

# A late save must not be missed. A request inside LastSeat can wait 30 s for a database connection,
# so there must be no open transaction for 40 s in a row.
wait_for_saves() {
  local quiet_since tries=150 open
  quiet_since=$(now_ms)
  while (($(now_ms) - quiet_since < 40000)); do
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || { bad "the app still has open transactions"; return; }
    open=$(db "SELECT count(*) FROM pg_stat_activity WHERE usename = 'lastseat' AND (xact_start IS NOT NULL OR state <> 'idle')" 2>/dev/null || echo unknown)
    [ "$open" = 0 ] || quiet_since=$(now_ms)
    sleep 1
  done
  echo "no open transaction from the app for 40 s"
}

run_test() { # TEST LOG
  local test=$1 log=$2 seconds=$CRASH_SECONDS offset offset_after start off_ms load probe watcher proof n label="" node="" container="" args=()
  case $test in
    app-crash) node=2 container=app label=app=lastseat ;;
    db-crash) node=1 container=postgres label=cnpg.io/cluster=db ;;
    app-node) node=2 seconds=$NODE_SECONDS ;;
    db-node) node=1 seconds=$NODE_SECONDS ;;
  esac
  checks
  offset=$(k6_clock)
  echo
  echo "== load"
  echo "2 new seats per second for $seconds s, users A and B at the same moment, user C $LATE s later. New connection each, 45 s timeout"
  ./probe.sh http://www.msftconnecttest.com/connecttest.txt "$tmp/internet" & probe=$!
  watch_cluster >"$tmp/story" & watcher=$!
  : >"$log"
  k6_load "$log" -e HOST="$HOST" -e SECONDS="$seconds" -e LATE="$LATE" & load=$!
  for _ in {1..600}; do [ ! -s "$log" ] || break; sleep 0.1; done
  start=$(awk -F'\t' 'NR == 1 { printf "%.0f", $3 - ($2 - 1) * 500 }' "$log")
  if [ -z "$start" ]; then
    bad "k6 did not start"
    touch "$tmp/stop" "$tmp/internet.stop"
    wait "$load" "$probe" "$watcher" || true
    return
  fi
  start=$((start - offset)) # on the laptop's clock
  echo "$(date -u -d "@$((start / 1000))" +%H:%M:%SZ) first booking"

  until_ms $((start + 25000))
  echo "$(stamp) memory in MB under load"
  each_node node_memory
  until_ms $((start + BEFORE * 1000))
  if [ -n "$node" ]; then args=(-v "failed_at=$(($(now_ms) + offset))"); fi
  if [ -n "$container" ]; then
    echo "$(stamp) SIGKILL asked for"
    crash "$node" "$container" || bad "the process was not killed"
    for _ in {1..30}; do
      proof=$(restarts "$node" "$label")
      [ "${proof%% *}" = 0 ] || break
      sleep 1
    done
    is "$(stamp) restarts and exit code of that container" "$proof" "1 137"
  elif [ -n "$node" ]; then
    echo "$(stamp) power off of seatops-$node asked for"
    az vm stop -g seatops-rg -n "seatops-$node" --skip-shutdown -o none || bad "the power off failed"
    off_ms=$(now_ms)
    echo "$(stamp) Azure says it is off"
    until_ms $((off_ms + (OFF - 60) * 1000))
    echo "$(stamp) memory in MB with seatops-$node off"
    for n in 1 2 3; do [ "$n" = "$node" ] || node_memory "$n"; done
    is "seatops-$node is Ready" "$(kc get node "seatops-$node" -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}')" Unknown
    until_ms $((off_ms + OFF * 1000))
    args+=(-v "off_until=$(($(now_ms) + offset))")
    echo "$(stamp) power on asked for"
    az vm start -g seatops-rg -n "seatops-$node" -o none || bad "the power on failed"
    echo "$(stamp) Azure says it is on"
  fi
  wait "$load" || bad "k6 failed"
  echo "$(stamp) load ended"
  touch "$tmp/internet.stop"
  wait "$probe"

  echo
  echo "== after the load"
  wait_healthy || touch "$tmp/bad" "$tmp/broken"
  for _ in {1..100}; do [ "$(copies_ready)" != "$copies" ] || break; sleep 3; done
  is "database copies ready" "$(copies_ready)" "$copies"
  wait_for_saves
  offset_after=$(k6_clock)
  echo "k6's clock against the laptop's: $offset ms before, $offset_after ms after"
  ((offset_after - offset < 300 && offset - offset_after < 300)) || bad "the two clocks drifted apart"
  check_credits
  awk -F'\t' '$3 != 200 { failed++; if (++run > worst) worst = run; next } { run = 0 }
    END { printf "another website, asked once a second: %d failed of %d, %d in a row\n", failed, NR, worst; exit worst > 1 }' "$tmp/internet" ||
    bad "the laptop's internet dropped"
  db "SELECT b.id, b.seat_id, upper(left(u.email, 1)), b.status FROM bookings b JOIN users u ON u.id = b.user_id ORDER BY b.id" | tr '|' '\t' >"$tmp/db" ||
    bad "could not read the bookings from the database"
  for _ in {1..20}; do [ "$(sed -n 's/.* alerts firing: //p' "$tmp/story" | tail -1)" != none ] || break; sleep 3; done
  touch "$tmp/stop"
  wait "$watcher"
  echo
  echo "== what the cluster did"
  cat "$tmp/story"
  echo
  echo "== result"
  awk -v seconds="$seconds" -v late="$LATE" "${args[@]}" -f bookings.awk "$tmp/db" "$log" || touch "$tmp/bad"
}

value() { sed -n "s/^$2: //p" "$1" | tail -1; } # FILE NAME
table() { # FILES
  local file s t row='%-9s %-10s %-7s %-46s %-5s %-7s %-14s %s\n'
  echo
  # shellcheck disable=SC2059 # the format is fixed, just above
  printf "$row" SETUP TEST FAILED RECOVERY LOST DOUBLE UNKNOWN RUN
  for file; do
    IFS=- read -r _ s t <<<"$(basename "$file" .txt)"
    # shellcheck disable=SC2059
    printf "$row" "$s" "${t%-*}" "$(value "$file" 'failed requests')" \
      "$(value "$file" 'recovery time' | sed 's/NOT RECOVERED, //; s/not needed, //')" "$(value "$file" 'lost bookings')" \
      "$(value "$file" 'double bookings')" "$(value "$file" 'unknown bookings' | sed 's/of which //')" "$(value "$file" RESULT)"
  done
}

files=()
for t; do
  run=1
  while [ -e "results/phase3-$setup-$t-$run.txt" ]; do run=$((run + 1)); done
  name=results/phase3-$setup-$t-$run
  files+=("$name.txt")
  tmp=$work/$t
  mkdir "$tmp"
  set +e # a test that stops halfway must still say so in its file
  (
    set -e
    header "Phase 3 failure test: $t in $setup, run $run. DEV check, not a final result."
    echo "Failures and recovery time: users A and B only. Lost, double and unknown bookings: all three users"
    echo
    wait_healthy || touch "$tmp/bad" "$tmp/broken"
    leader_to_node_1 || bad "could not move the Kubernetes controller leader to seatops-1"
    ./seatops.sh setup "$setup" >"$tmp/setup" 2>&1 || { tail -20 "$tmp/setup"; bad "the setup failed"; touch "$tmp/broken"; }
    if [ ! -e "$tmp/broken" ]; then run_test "$t" "$name.tsv"; fi
    echo
    if [ -e "$tmp/bad" ]; then echo "RESULT: BAD RUN"; else echo "RESULT: valid"; fi
  ) 2>&1 | tee "$name.txt"
  set -e
  if ! grep -q '^RESULT: ' "$name.txt"; then
    printf 'BAD RUN: the test script itself stopped halfway\nRESULT: BAD RUN\n' | tee -a "$name.txt"
    break
  fi
  [ ! -e "$tmp/broken" ] || { echo "Stopped: the cluster did not come back"; break; }
  if [ "$t" = none ] && [ "$(value "$name.txt" 'failed requests')" != 0 ]; then echo "Stopped: requests failed with nothing broken"; break; fi
done
table "${files[@]}"
