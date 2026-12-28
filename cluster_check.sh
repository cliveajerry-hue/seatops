#!/usr/bin/env bash
# Checks a running cluster and writes a result file.
# Usage: ./cluster_check.sh [FILE], default results/phase1-cluster.txt
set -euo pipefail
cd "$(dirname "$0")"
. ./results.sh
CURL_IMAGE=docker.io/curlimages/curl:8.9.1@sha256:8addc281f0ea517409209f76832b6ddc2cabc3264feb1ebbec2a2521ffad24e4
out=${1:-results/phase1-cluster.txt}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Runs FUNCTION for nodes 1, 2 and 3 at the same time and prints the answers in order.
each_node() {
  local n pids=()
  for n in 1 2 3; do "$1" "$n" >"$tmp/$1.$n" 2>&1 & pids+=($!); done
  for n in 1 2 3; do wait "${pids[n - 1]}" || echo "FAILED on node $n" >>"$tmp/$1.$n"; done
  cat "$tmp/$1".[123]
}

node_state() {
  # shellcheck disable=SC2016 # expands on the node
  ./seatops.sh ssh "$1" 'sudo bash -c '\''
    tls=/var/lib/rancher/k3s/server/tls/etcd
    health=$(curl -sS --cacert $tls/server-ca.crt --cert $tls/client.crt --key $tls/client.key https://127.0.0.1:2382/health)
    echo "$(hostname): up $(cut -d. -f1 /proc/uptime) s, etcd $health"
    free -m | sed -n "1,2p"
    grep -q "\"health\":\"true\"" <<<"$health"
  '\'''
}

# Ten new connections from a pod on this node to the public name, as cert-manager's self check does.
# Any HTTP answer will do. Port 80 has no page, so 404 is the good one.
self_check() {
  local pod=self-check-$1
  kc -n web delete pod "$pod" --ignore-not-found >/dev/null
  kc -n web run "$pod" --image="$CURL_IMAGE" --restart=Never --overrides="{\"spec\":{\"nodeName\":\"seatops-$1\"}}" -- \
    -s -m 10 -o /dev/null -H 'Connection: close' -w '%{http_code} ' "http://$HOST/?[1-10]" >/dev/null
  kc -n web wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=120s >/dev/null
  echo "pod on seatops-$1: $(kc -n web logs "$pod")"
  kc -n web delete pod "$pod" >/dev/null
}

# 30 requests straight to one node. Traefik adds its own pod name, the page adds its node.
same_node() {
  ./seatops.sh ssh 1 "seq 30 | xargs -P 10 -I{} curl -s -m 10 --resolve $HOST:443:10.0.1.1$1 https://$HOST/" | tr -d '\r' |
    awk -v pods="$(cat "$tmp/pods")" -v node="seatops-$1" '
      BEGIN { n = split(pods, line, "\n"); for (i = 1; i <= n; i++) { split(line[i], f, " "); at[f[1]] = f[2] } }
      /^Name: / { page = $2 }
      /^X-Forwarded-Server: / { traefik = at[$2] }
      /^$/ { if (page != "") count["Traefik on " traefik ", page on " page]++; page = traefik = "" }
      END { if (page != "") count["Traefik on " traefik ", page on " page]++
            for (c in count) printf "sent to %s: %s: %d\n", node, c, count[c] }' | sort
}

native_lb() { kc -n web annotate service page "traefik.io/service.nativelb=$1" --overwrite >/dev/null; sleep 10; }

{
  header "Phase 1 cluster check."
  echo
  echo "== nodes"
  kc get nodes -o wide | awk '{print $1, $2, $3, $5, $6}' | column -t
  kc get nodes -o 'jsonpath={range .items[*]}{.metadata.name}{" etcd voting member: "}{.status.conditions[?(@.type=="EtcdIsVoter")].status}{"\n"}{end}'
  echo
  echo "== etcd health and memory in MB, with nothing using the page"
  each_node node_state
  echo
  echo "== copies"
  kc -n kube-system get daemonset/traefik deployment/coredns -o 'custom-columns=NAME:.metadata.name,WANTED:.status.desiredNumberScheduled,REPLICAS:.spec.replicas'
  kc -n web get pods -l app=page -o wide --no-headers | awk '{print $1, $3, $7}'
  echo
  echo "== public name from a pod on each node"
  each_node self_check
  echo
  echo "== page over HTTPS from the laptop"
  curl -4 -sS -m 10 -w '\nstatus %{http_code}, certificate check %{ssl_verify_result} (0 is valid)\n' "https://$HOST/" | tail -1
  openssl s_client -connect "$HOST:443" -servername "$HOST" </dev/null 2>/dev/null |
    openssl x509 -noout -subject -issuer -serial -dates -ext subjectAltName
  echo "certificate requests in this cluster: $(kc -n web get certificaterequest -o name | paste -sd ' ')"
  echo
  kc -n kube-system get pods -l app.kubernetes.io/name=traefik -o 'jsonpath={range .items[*]}{.metadata.name}{" "}{.spec.nodeName}{"\n"}{end}' >"$tmp/pods"
  echo "== which node's page answers each Traefik, 30 requests per node"
  each_node same_node
  echo
  echo "== the same with native load balancing off, to show that it matters"
  trap 'native_lb true; rm -rf "$tmp"' EXIT
  native_lb false
  each_node same_node
} | tee "$out"
