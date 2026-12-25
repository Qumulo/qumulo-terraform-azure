terraform {
  required_version = ">= 1.12.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.0"
    }
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.0"
    }
  }
}

provider "azurerm" {
  subscription_id = var.azure_subscription_id
  features {}
}

provider "azapi" {
  subscription_id = var.azure_subscription_id
}

#An identity named in cluster_node_identity_id or provisioner_identity_id can be in another
#subscription. These two only look it up.
provider "azurerm" {
  alias                           = "node_identity"
  subscription_id                 = local.node_identity_parts.subscription_id
  resource_provider_registrations = "none"
  features {}
}

provider "azurerm" {
  alias                           = "provisioner_identity"
  subscription_id                 = local.provisioner_identity_parts.subscription_id
  resource_provider_registrations = "none"
  features {}
}
