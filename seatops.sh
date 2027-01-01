#!/usr/bin/env bash
# Creates, destroys and lists the SeatOps cluster in Azure. Run it from Git Bash on Windows.
set -euo pipefail
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1 # stops Git Bash from rewriting Azure ids that start with a slash

LOCATION=belgiumcentral
STATE_RG=seatops-state-rg
KEY="$HOME/.ssh/seatops_ed25519"
KNOWN_HOSTS="$HOME/.ssh/seatops_known_hosts"
WIN_HOME=$(cygpath -m "$HOME") # kubectl is a Windows program
KUBE="$WIN_HOME/.kube/seatops.yaml"
SAVED_CERT="$WIN_HOME/.seatops/seatops-tls.yaml" # holds the private key, so it stays outside the repo

usage() {
  cat <<'USAGE'
./seatops.sh plan        show what up would change
./seatops.sh up          create the cluster and the page, or point the firewall at your current IP
./seatops.sh setup NAME  wipe LastSeat and its data, then start it as basic or hardened
./seatops.sh down        destroy everything except the state storage
./seatops.sh status      list what is running and its cost per hour
./seatops.sh ssh N [cmd] open a shell on node 1, 2 or 3, or run a command there
USAGE
}

azt() { az "$@" -o tsv | tr -d '\r'; }
tf() { terraform -chdir=terraform "$@"; }
kc() { kubectl --kubeconfig "$KUBE" "$@"; }

node_ssh() { # NODE [command]
  local node=$1
  shift
  ssh -i "$KEY" -p "5000$node" -o IdentitiesOnly=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 \
    -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" "seatops@$HOST" "$@"
}

my_ip() {
  local ip
  ip=$(curl -4 -fsS -m 10 https://api.ipify.org)
  [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "Could not read your public IPv4 address." >&2; return 1; }
  echo "$ip"
}

# terraform plan does not notice a missing image, and the apply then fails halfway.
check_image() {
  local urn
  urn=$(awk -F'"' '/source_image_reference/ {on = 1; next} on && /}/ {exit} on {printf "%s%s", sep, $2; sep = ":"}' terraform/main.tf)
  az vm image show -l "$LOCATION" --urn "$urn" -o none ||
    { echo "Stopped: could not find VM image $urn in $LOCATION." >&2; return 1; }
  echo "VM image $urn is available in $LOCATION"
}

create_state_storage() {
  echo "Creating the Terraform state storage in $STATE_RG"
  az group create -n "$STATE_RG" -l "$LOCATION" -o none
  az storage account create -n "$STATE_ACCOUNT" -g "$STATE_RG" -l "$LOCATION" --sku Standard_LRS \
    --min-tls-version TLS1_2 --allow-blob-public-access false --allow-shared-key-access false -o none
  az storage account blob-service-properties update -n "$STATE_ACCOUNT" -g "$STATE_RG" \
    --enable-versioning true -o none
  az storage container-rm create -n tfstate --storage-account "$STATE_ACCOUNT" -g "$STATE_RG" -o none
  az role assignment create --role "Storage Blob Data Contributor" \
    --assignee-object-id "$(azt ad signed-in-user show --query id)" --assignee-principal-type User \
    --scope "$(azt storage account show -n "$STATE_ACCOUNT" -g "$STATE_RG" --query id)" -o none
}

# Signs in to the state storage and sets the Terraform inputs.
prepare() {
  ARM_SUBSCRIPTION_ID=$(azt account show --query id)
  export ARM_SUBSCRIPTION_ID
  # Storage account and DNS names must be unique across Azure, and must stay the same between rebuilds.
  local suffix tries=1
  suffix=$(printf %s "$ARM_SUBSCRIPTION_ID" | sha256sum | cut -c1-10)
  STATE_ACCOUNT="seatopsstate$suffix"

  [ -f "$KEY" ] || { mkdir -p "$HOME/.ssh"; ssh-keygen -q -t ed25519 -N '' -C seatops -f "$KEY"; }
  TF_VAR_ssh_public_key=$(cat "$KEY.pub")
  export TF_VAR_ssh_public_key TF_VAR_dns_label="seatops-$suffix"

  if ! az storage account show -n "$STATE_ACCOUNT" -g "$STATE_RG" -o none 2>/dev/null; then
    create_state_storage
    tries=12 # a new role assignment can take a few minutes to work
  fi
  until tf init -input=false -reconfigure \
    -backend-config="resource_group_name=$STATE_RG" \
    -backend-config="storage_account_name=$STATE_ACCOUNT" \
    -backend-config="container_name=tfstate" \
    -backend-config="key=seatops.tfstate" \
    -backend-config="use_azuread_auth=true" >/dev/null; do
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || return 1
    echo "Waiting for access to the state storage"
    sleep 20
  done
}

fetch_k3s() { # NODE
  local tries=20
  until node_ssh "$1" true 2>/dev/null; do
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || { echo "Node $1 does not answer on SSH." >&2; return 1; }
    sleep 5
  done
  node_ssh "$1" "sudo bash -s fetch" <cluster/install-k3s.sh
}

start_k3s() { # NODE [TOKEN]. The token goes over stdin, so it is in no command line, log or local file.
  { printf 'export K3S_TOKEN=%q\n' "${2:-}"; cat cluster/install-k3s.sh; } |
    node_ssh "$1" "sudo bash -s start $1 $HOST"
}

issue() { # NAME ACME_SERVER
  sed "s#NAME#$1#; s#SERVER#$2#" cluster/issuer.yaml | kc apply -f -
  # A certificate asked for before the issuer is ready waits minutes for the next try.
  kc -n web wait --for=condition=Ready "issuer/$1" --timeout=120s
  sed "s#NAME#$1#; s#HOST#$HOST#" cluster/certificate.yaml | kc apply -f -
  kc -n web wait --for=condition=Ready "certificate/$1" --timeout=300s && return
  kc -n web describe certificate,certificaterequest,order,challenge >&2
  # Left in place, cert-manager would keep trying and use up the weekly limit.
  kc -n web delete certificate "$1"
  echo "Stopped: no certificate for $1. The reason is above." >&2
  return 1
}

cluster_up() {
  local n token pids=()
  echo "Downloading k3s on the 3 nodes"
  for n in 1 2 3; do fetch_k3s "$n" & pids+=($!); done
  for n in "${pids[@]}"; do wait "$n"; done

  local manifests=/var/lib/rancher/k3s/server/manifests
  node_ssh 1 "sudo mkdir -p $manifests && sudo tee $manifests/traefik-config.yaml >/dev/null" <cluster/traefik.yaml
  start_k3s 1
  token=$(node_ssh 1 sudo cat /var/lib/rancher/k3s/server/token)
  start_k3s 2 "$token" # one at a time, because etcd adds one member at a time
  start_k3s 3 "$token"

  mkdir -p "$HOME/.kube" "$HOME/.seatops"
  (umask 077; node_ssh 1 sudo cat /etc/rancher/k3s/k3s.yaml | sed "s#https://127.0.0.1:6443#https://$HOST:6443#" >"$KUBE")
  kc wait --for=condition=Ready node/seatops-1 node/seatops-2 node/seatops-3 --timeout=180s

  # cert-manager only looks for the Gateway API when it starts.
  local crds=(crd/gateways.gateway.networking.k8s.io crd/httproutes.gateway.networking.k8s.io)
  kc wait --for=create "${crds[@]}" --timeout=300s
  kc wait --for=condition=Established "${crds[@]}" --timeout=60s
  kc apply -f cluster/cert-manager.yaml -f cluster/page.yaml -f cluster/cnpg.yaml
  kc apply -k cluster/monitoring
  kc -n kube-system wait --for=create daemonset/traefik --timeout=300s
  kc -n kube-system rollout status daemonset/traefik --timeout=300s
  kc -n web rollout status daemonset/page --timeout=300s
  kc -n cert-manager wait --for=create deployment/cert-manager deployment/cert-manager-webhook --timeout=300s
  kc -n cert-manager wait --for=condition=Available deployment --all --timeout=300s
  kc -n cnpg-system wait --for=create deployment/cloudnative-pg --timeout=300s
  kc -n cnpg-system rollout status deployment/cloudnative-pg --timeout=300s

  kc -n monitoring rollout status deployment/prometheus --timeout=300s
  kc -n monitoring rollout status deployment/grafana --timeout=300s

  # k3s runs one DNS copy. Its manifest sets neither of these, so k3s leaves them alone when it restarts.
  kc -n kube-system scale deployment/coredns --replicas=3
  kc -n kube-system patch service kube-dns -p '{"spec":{"trafficDistribution":"PreferSameNode"}}'
  kc -n kube-system rollout status deployment/coredns --timeout=120s

  if ! kc -n web get secret seatops-tls >/dev/null 2>&1; then
    if [ -f "$SAVED_CERT" ]; then
      echo "Restoring the saved certificate" # before the Certificate exists, or cert-manager asks for a new one
      kc create -f "$SAVED_CERT"
    else
      issue seatops-staging https://acme-staging-v02.api.letsencrypt.org/directory
    fi
  fi
  issue seatops-tls https://acme-v02.api.letsencrypt.org/directory
  (umask 077; kc -n web get secret seatops-tls -o yaml | sed -E '/^  (uid|resourceVersion|creationTimestamp):/d' >"$SAVED_CERT.new")
  grep -q '^  tls.key: .' "$SAVED_CERT.new"
  mv "$SAVED_CERT.new" "$SAVED_CERT"

  curl -fsS -m 10 --retry 20 --retry-delay 3 --retry-all-errors "https://$HOST/" >/dev/null
  echo "https://$HOST/ is up"
}

setup() { # basic or hardened. Always starts from an empty database.
  local dir=cluster/$1
  kc delete namespace lastseat --ignore-not-found --timeout=180s
  kc apply -k "$dir" -l step=data
  # Made here and sent over stdin, so the key is in no file, log or command line.
  printf '{"apiVersion":"v1","kind":"Secret","metadata":{"name":"jwt","namespace":"lastseat"},"stringData":{"key":"%s"}}' \
    "$(openssl rand -hex 32)" | kc create -f -
  kc -n lastseat wait --for=condition=Ready cluster/db --timeout=420s
  kc -n lastseat rollout status deployment/redis --timeout=120s
  kc apply -k "$dir" -l step=migrate
  kc -n lastseat wait --for=condition=Complete job/migrate --timeout=240s ||
    { kc -n lastseat logs job/migrate --tail=30 >&2; return 1; }
  kc apply -k "$dir" -l step=app
  kc -n lastseat rollout status deployment/app --timeout=180s
  curl -fsS -m 10 --retry 20 --retry-delay 3 --retry-all-errors "https://$HOST/health"
  kc label namespace lastseat "setup=$1"
  echo "LastSeat runs as $1 on https://$HOST/docs"
}

status() {
  # Lists the whole subscription, so a stray resource in any group shows up. cost.awk skips alertsense-rg.
  local resources
  resources=$(azt resource list --query "[].[type,name,resourceGroup]")
  printf '%s\n' "$resources" | sed '/^$/d' | awk -f cost.awk
}

cmd=${1:-}
shift || true
case $cmd in
  plan | up)
    command -v kubectl >/dev/null || { echo "Stopped: kubectl is not installed. See CLAUDE.md." >&2; exit 1; }
    check_image
    TF_VAR_my_ip=$(my_ip)
    export TF_VAR_my_ip
    prepare
    if [ "$cmd" = plan ]; then
      tf plan -input=false "$@"
    else
      tf apply "$@"
      HOST=$(tf output -raw hostname)
      cluster_up
    fi
    ;;
  down)
    export TF_VAR_my_ip=127.0.0.1 # required input, not used by destroy
    prepare
    tf destroy "$@"
    rm -f "$KNOWN_HOSTS" "$KUBE" # the next cluster has new keys
    status
    ;;
  setup)
    [[ ${1:-} =~ ^(basic|hardened)$ ]] || { usage; exit 1; }
    HOST=$(tf output -raw hostname)
    setup "$1"
    ;;
  status) status ;;
  ssh)
    [[ ${1:-} =~ ^[123]$ ]] || { usage; exit 1; }
    node=$1
    shift
    HOST=${HOST:-$(tf output -raw hostname)} # results.sh sets it, which saves 3 seconds per call
    node_ssh "$node" "$@"
    ;;
  *) usage; exit 1 ;;
esac
