# Shared by the scripts that write result files. Source it from the repo root.
# shellcheck shell=bash
export MSYS_NO_PATHCONV=1
KUBE="$(cygpath -m "$HOME")/.kube/seatops.yaml"
kc() { kubectl --kubeconfig "$KUBE" "$@"; }
# shellcheck disable=SC2034 # used by the scripts that source this
HOST=$(kc config view --minify -o 'jsonpath={.clusters[0].cluster.server}' | sed 's#https://##; s#:6443##')

header() { # TITLE
  echo "$1"
  echo "Commit: $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- . ':!results' || echo ' plus uncommitted changes')"
  echo "Setup: 3 x Standard_B2as_v2 in belgiumcentral, Ubuntu image $(sed -n 's/.*version   = "\(24[^"]*\)".*/\1/p' terraform/main.tf), $(kc version -o yaml | sed -n 's/^  gitVersion: \(.*k3s.*\)/k3s \1/p')"
  echo "Started: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
