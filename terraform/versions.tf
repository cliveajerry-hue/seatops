terraform {
  required_version = "1.17.3"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "5.16.0"
    }
  }

  # seatops.sh fills in the storage account name. The backend locks the state with a blob lease.
  backend "azurerm" {}
}

provider "azurerm" {
  # Only the providers this project needs are registered, by hand.
  resource_provider_registrations = "none"
  features {}
}
