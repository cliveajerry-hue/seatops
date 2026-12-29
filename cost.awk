# Reads "type<TAB>name<TAB>resource group" lines and prints the list price per hour.
# Prices: belgiumcentral list prices in USD from https://prices.azure.com on 2026-12-28.
# shortcut: every VM is priced as a running Standard_B2as_v2 and every disk as a 32 GB Premium SSD,
# change this when Terraform uses more than one size.
BEGIN {
  FS = "\t"
  price["microsoft.compute/virtualmachines"]       = 0.0864
  price["microsoft.compute/disks"]                 = 5.807138 / 730
  price["microsoft.network/loadbalancers"]         = 0.025
  price["microsoft.network/publicipaddresses"]     = 0.005
  price["microsoft.network/networkinterfaces"]     = 0
  price["microsoft.network/networksecuritygroups"] = 0
  price["microsoft.network/networkwatchers"]       = 0
  price["microsoft.network/virtualnetworks"]       = 0
  price["microsoft.storage/storageaccounts"]       = 0
  price["microsoft.managedidentity/userassignedidentities"] = 0
}
{
  type = tolower($1)
  if (tolower($3) == "alertsense-rg") next
  if (type in price) {
    total += price[type]
    printf "%-42s %-32s %-18s $%.4f\n", type, $2, tolower($3), price[type]
  } else {
    unknown++
    printf "%-42s %-32s %-18s PRICE UNKNOWN\n", type, $2, tolower($3)
  }
}
END {
  printf "Total: $%.4f per hour\n", total
  if (unknown) printf "WARNING: %d resource(s) are not in the price list, so the total is too low.\n", unknown
}
