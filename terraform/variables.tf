variable "my_ip" {
  description = "The only IPv4 address allowed to reach SSH and the Kubernetes API."
  type        = string

  validation {
    condition     = can(cidrhost("${var.my_ip}/32", 0)) && var.my_ip != "0.0.0.0"
    error_message = "my_ip must be a single IPv4 address."
  }
}

variable "ssh_public_key" {
  description = "Public half of the SSH key for the VMs."
  type        = string
}

variable "dns_label" {
  description = "First part of the public name: <dns_label>.<region>.cloudapp.azure.com."
  type        = string
}
