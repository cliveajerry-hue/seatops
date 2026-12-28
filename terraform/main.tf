locals {
  node_count = 3

  # Public traffic. The Kubernetes API is on the load balancer too, but the firewall limits it to my_ip.
  lb_ports = { http = 80, https = 443, k8s-api = 6443 }
}

resource "azurerm_resource_group" "main" {
  name     = "seatops-rg"
  location = "belgiumcentral"
}

# Azure creates a network watcher in its own resource group unless the region already has one.
# Owning it here means destroy removes it.
resource "azurerm_network_watcher" "main" {
  name                = "seatops-watcher"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
}

resource "azurerm_virtual_network" "main" {
  name                = "seatops-vnet"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  address_space       = ["10.0.0.0/16"]

  depends_on = [azurerm_network_watcher.main]
}

resource "azurerm_subnet" "nodes" {
  name                            = "nodes"
  resource_group_name             = azurerm_resource_group.main.name
  virtual_network_name            = azurerm_virtual_network.main.name
  address_prefixes                = ["10.0.1.0/24"]
  default_outbound_access_enabled = false
}

# Azure's default rules allow traffic inside the network and deny everything else from the internet.
resource "azurerm_network_security_group" "nodes" {
  name                = "seatops-nsg"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  # The booking API is public, and Let's Encrypt must reach port 80.
  #trivy:ignore:AZU-0047
  security_rule {
    name                       = "web-from-anywhere"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_address_prefix      = "Internet"
    source_port_range          = "*"
    destination_address_prefix = "*"
    destination_port_ranges    = ["80", "443"]
  }

  security_rule {
    name                       = "admin-from-my-ip"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_address_prefix      = "${var.my_ip}/32"
    source_port_range          = "*"
    destination_address_prefix = "*"
    destination_port_ranges    = ["22", "6443"]
  }
}

resource "azurerm_subnet_network_security_group_association" "nodes" {
  subnet_id                 = azurerm_subnet.nodes.id
  network_security_group_id = azurerm_network_security_group.nodes.id
}

resource "azurerm_public_ip" "lb" {
  name                = "seatops-ip"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  allocation_method   = "Static"
  sku                 = "Standard"
  domain_name_label   = var.dns_label
}

resource "azurerm_lb" "main" {
  name                = "seatops-lb"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name
  sku                 = "Standard"

  frontend_ip_configuration {
    name                 = "public"
    public_ip_address_id = azurerm_public_ip.lb.id
  }
}

resource "azurerm_lb_backend_address_pool" "nodes" {
  name            = "nodes"
  loadbalancer_id = azurerm_lb.main.id
}

# Asks the Traefik on each node if it is alive. One missed answer takes the node out.
resource "azurerm_lb_probe" "traefik" {
  name                = "traefik"
  loadbalancer_id     = azurerm_lb.main.id
  protocol            = "Http"
  port                = 8080
  request_path        = "/ping"
  interval_in_seconds = 5
  probe_threshold     = 1
}

resource "azurerm_lb_probe" "k8s_api" {
  name                = "k8s-api"
  loadbalancer_id     = azurerm_lb.main.id
  protocol            = "Tcp"
  port                = 6443
  interval_in_seconds = 5
  probe_threshold     = 1
}

resource "azurerm_lb_rule" "tcp" {
  for_each = local.lb_ports

  name                           = each.key
  loadbalancer_id                = azurerm_lb.main.id
  protocol                       = "Tcp"
  frontend_port                  = each.value
  backend_port                   = each.value
  frontend_ip_configuration_name = "public"
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.nodes.id]
  probe_id                       = each.key == "k8s-api" ? azurerm_lb_probe.k8s_api.id : azurerm_lb_probe.traefik.id
  disable_outbound_snat          = true
}

resource "azurerm_lb_outbound_rule" "internet" {
  name                    = "internet"
  loadbalancer_id         = azurerm_lb.main.id
  protocol                = "All"
  backend_address_pool_id = azurerm_lb_backend_address_pool.nodes.id

  frontend_ip_configuration {
    name = "public"
  }
}

# SSH to node 1 is port 50001, node 2 is 50002, node 3 is 50003.
resource "azurerm_lb_nat_rule" "ssh" {
  count = local.node_count

  name                           = "ssh-${count.index + 1}"
  resource_group_name            = azurerm_resource_group.main.name
  loadbalancer_id                = azurerm_lb.main.id
  protocol                       = "Tcp"
  frontend_port                  = 50001 + count.index
  backend_port                   = 22
  frontend_ip_configuration_name = "public"
}

# The firewall is attached to the subnet, which Trivy does not see from here.
#trivy:ignore:AZU-0068
resource "azurerm_network_interface" "node" {
  count = local.node_count

  name                = "seatops-${count.index + 1}-nic"
  location            = azurerm_resource_group.main.location
  resource_group_name = azurerm_resource_group.main.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.nodes.id
    private_ip_address_allocation = "Static"
    private_ip_address            = "10.0.1.1${count.index + 1}" # etcd needs addresses that never change
  }
}

resource "azurerm_network_interface_backend_address_pool_association" "node" {
  count = local.node_count

  network_interface_id    = azurerm_network_interface.node[count.index].id
  ip_configuration_name   = "internal"
  backend_address_pool_id = azurerm_lb_backend_address_pool.nodes.id
}

resource "azurerm_network_interface_nat_rule_association" "ssh" {
  count = local.node_count

  network_interface_id  = azurerm_network_interface.node[count.index].id
  ip_configuration_name = "internal"
  nat_rule_id           = azurerm_lb_nat_rule.ssh[count.index].id
}

# No zone is set: zones 2 and 3 are blocked for this size on this subscription.
resource "azurerm_linux_virtual_machine" "node" {
  count = local.node_count

  name                            = "seatops-${count.index + 1}"
  location                        = azurerm_resource_group.main.location
  resource_group_name             = azurerm_resource_group.main.name
  size                            = "Standard_B2as_v2"
  admin_username                  = "seatops"
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.node[count.index].id]
  secure_boot_enabled             = true
  vtpm_enabled                    = true

  admin_ssh_key {
    username   = "seatops"
    public_key = var.ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = 32
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "24.04.202612220"
  }

  # The firewall must be in place before a VM is reachable.
  depends_on = [azurerm_subnet_network_security_group_association.nodes]
}
