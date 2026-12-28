output "hostname" {
  value = azurerm_public_ip.lb.fqdn
}

output "private_ips" {
  value = azurerm_network_interface.node[*].private_ip_address
}
