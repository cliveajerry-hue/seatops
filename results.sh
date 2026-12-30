# Shared by the scripts that write result files. Source it from the repo root.
# shellcheck shell=bash
export MSYS_NO_PATHCONV=1
KUBE="$(cygpath -m "$HOME")/.kube/seatops.yaml"
kc() { kubectl --kubeconfig "$KUBE" "$@"; }
HOST=$(kc config view --minify -o 'jsonpath={.clusters[0].cluster.server}' | sed 's#https://##; s#:6443##')
export HOST

header() { # TITLE
  echo "$1"
  echo "Commit: $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- . ':!results' || echo ' plus uncommitted changes')"
  echo "Setup: 3 x Standard_B2as_v2 in belgiumcentral, Ubuntu image $(sed -n 's/.*version   = "\(24[^"]*\)".*/\1/p' terraform/main.tf), $(kc version -o yaml | sed -n 's/^  gitVersion: \(.*k3s.*\)/k3s \1/p')"
  echo "Started: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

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

# Runs FUNCTION for nodes 1, 2 and 3 at the same time and prints the answers in order. Needs a folder in $tmp.
each_node() {
  local n pids=()
  # shellcheck disable=SC2154 # set by the scripts that source this
  for n in 1 2 3; do "$1" "$n" >"$tmp/$1.$n" 2>&1 & pids+=($!); done
  for n in 1 2 3; do wait "${pids[n - 1]}" || echo "FAILED on node $n" >>"$tmp/$1.$n"; done
  cat "$tmp/$1".[123]
}

node_memory() {
  ./seatops.sh ssh "$1" free -m | awk -v node="seatops-$1" '/^Mem:/ {printf "%s: used %d, available %d, total %d\n", node, $3, $7, $2}'
}

# For the scripts that use LastSeat.
primary() { kc -n lastseat get cluster db -o 'jsonpath={.status.currentPrimary}'; }
db() { # SQL, answered by the main copy
  kc -n lastseat exec "$(primary)" -c postgres -- \
    psql -d lastseat -XqAtc "$1" | tr -d '\r'
}

# Sends a request and sets status, seconds and body. A status of 000 means no answer.
api() { # METHOD PATH TOKEN [curl arguments]
  local method=$1 path=$2 token=$3 out
  shift 3
  out=$(curl -4 -s -m 40 -X "$method" "https://$HOST$path" -H 'Content-Type: application/json' \
    ${token:+-H "Authorization: Bearer $token"} -w '\n%{http_code} %{time_total}' "$@") || true
  # shellcheck disable=SC2034 # used by the scripts that source this
  read -r status seconds <<<"${out##*$'\n'}"
  body=${out%$'\n'*}
}
field() { sed -E "s/.*\"$1\":\"?([^\",}]+).*/\1/" <<<"$body"; } # NAME, from the last answer
