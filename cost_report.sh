#!/usr/bin/env bash
# Asks Azure's activity log when seatops-rg was created and deleted, and writes the list price of each session to results/cost.txt.
# Azure keeps that log for 90 days. An event can take a few minutes to show up, so run it a while after ./seatops.sh down.
set -euo pipefail
cd "$(dirname "$0")"
rate=$(for _ in 1 2 3; do printf 'Microsoft.Compute/virtualMachines\tvm\tx\nMicrosoft.Compute/disks\tdisk\tx\n'; done |
  cat - <(printf 'Microsoft.Network/loadBalancers\tlb\tx\nMicrosoft.Network/publicIPAddresses\tip\tx\n') | awk -f cost.awk | sed -n 's/^Total: \$\([0-9.]*\) per hour$/\1/p')
az monitor activity-log list --resource-group seatops-rg --offset 89d --max-events 5000 \
  --query "[?status.value=='Started' && (operationName.value=='Microsoft.Resources/subscriptions/resourceGroups/write' || operationName.value=='Microsoft.Resources/subscriptions/resourceGroups/delete')].[eventTimestamp, operationName.value]" -o tsv |
  "$(command -v python3 || command -v python)" -c '
import datetime, sys
rate = float(sys.argv[1])
events = sorted(line.split() for line in sys.stdin if line.strip())
start, hours = None, 0
print(f"List price: {rate:.4f} USD per hour for 3 VMs, 3 disks, the load balancer and the public IP (cost.awk).")
print("Not included: network traffic and the storage of the Terraform state. Azure billing can differ, this is not an invoice.")
print("Times from the Azure activity log, in UTC. Every session counts in full, from the create to the delete of seatops-rg.")
print("\ncreated              deleted              hours   USD")
for time, name in events:
    when = datetime.datetime.fromisoformat(time[:19])
    if name.endswith("write"):
        start = start or when
    elif start:
        length = (when - start).total_seconds() / 3600
        hours += length
        print(f"{start.isoformat()}Z {when.isoformat()}Z {length:6.2f} {length * rate:5.2f}")
        start = None
print(f"total: {hours:.2f} hours, {hours * rate:.2f} USD" + (", and seatops-rg still exists" if start else ""))' "$rate" |
  tr -d '\r' | tee results/cost.txt
