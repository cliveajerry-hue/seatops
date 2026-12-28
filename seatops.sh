#!/usr/bin/env bash
# Creates, destroys and lists the SeatOps cluster in Azure. Run it from Git Bash on Windows.
set -euo pipefail
cd "$(dirname "$0")"
export MSYS_NO_PATHCONV=1 # stops Git Bash from rewriting Azure ids that start with a slash

LOCATION=belgiumcentral
STATE_RG=seatops-state-rg
KEY="$HOME/.ssh/seatops_ed25519"
KNOWN_HOSTS="$HOME/.ssh/seatops_known_hosts"

usage() {
  cat <<'USAGE'
./seatops.sh plan        show what up would change
./seatops.sh up          create everything, or point the firewall at your current IP
./seatops.sh down        destroy everything except the state storage
./seatops.sh status      list what is running and its cost per hour
./seatops.sh ssh N [cmd] open a shell on node 1, 2 or 3, or run a command there
USAGE
}

azt() { az "$@" -o tsv | tr -d '\r'; }
tf() { terraform -chdir=terraform "$@"; }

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
    check_image
    TF_VAR_my_ip=$(my_ip)
    export TF_VAR_my_ip
    prepare
    if [ "$cmd" = plan ]; then tf plan -input=false "$@"; else tf apply "$@"; fi
    ;;
  down)
    export TF_VAR_my_ip=127.0.0.1 # required input, not used by destroy
    prepare
    tf destroy "$@"
    rm -f "$KNOWN_HOSTS" # the next VMs have new host keys
    status
    ;;
  status) status ;;
  ssh)
    [[ ${1:-} =~ ^[123]$ ]] || { usage; exit 1; }
    node=$1
    shift
    host=$(tf output -raw hostname)
    exec ssh -i "$KEY" -p "5000$node" -o IdentitiesOnly=yes -o ConnectTimeout=15 \
      -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" "seatops@$host" "$@"
    ;;
  *) usage; exit 1 ;;
esac
