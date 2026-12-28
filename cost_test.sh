#!/usr/bin/env bash
# Checks cost.awk against a made-up resource list.
set -euo pipefail
cd "$(dirname "$0")"

vm='Microsoft.Compute/virtualMachines\tseatops-1\tseatops-rg\n'
disk='Microsoft.Compute/disks\tdisk-1\tSEATOPS-RG\n'
rest='Microsoft.Network/loadBalancers\tlb\tseatops-rg\nMicrosoft.Network/publicIPAddresses\tip\tseatops-rg\n'

full=$(printf '%b' "$vm$vm$vm$disk$disk$disk$rest" | awk -f cost.awk)
grep -q 'Total: .0\.3131 per hour' <<<"$full"

hidden=$(printf 'Microsoft.App/containerApps\tdemo\talertsense-rg\n' | awk -f cost.awk)
[ "$hidden" = "Total: \$0.0000 per hour" ]

unknown=$(printf 'Microsoft.Sql/servers\tdb\tother-rg\n' | awk -f cost.awk)
grep -q 'WARNING: 1 resource' <<<"$unknown"

echo "cost_test: ok"
