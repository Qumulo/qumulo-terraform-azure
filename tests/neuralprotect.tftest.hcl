#Plan-only tests for the optional NeuralProtect appliance (neuralprotect.tf). Every provider is
#mocked, so no credentials or network access are needed.

mock_provider "azurerm" {}

mock_provider "azurerm" {
  alias = "dns"
}

mock_provider "azapi" {}
mock_provider "random" {}
mock_provider "external" {}

mock_provider "qumulo" {}

override_resource {
  target          = qumulo_filesystem_azure.cluster
  override_during = plan
  values = {
    cluster_version = "7.10.1"
    cluster_reference = {
      cluster_name        = "CNQ-TEST"
      cluster_uuid        = "11111111-1111-1111-1111-111111111111"
      endpoint_ips        = ["10.0.1.10"]
      resource_group_name = "rg-qumulo-test"
      subnet_id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-network-rg/providers/Microsoft.Network/virtualNetworks/my-vnet/subnets/my-subnet"
      uses_floating_ips   = true
    }
  }
}

override_data {
  target = data.azurerm_subnet.selected
  values = {
    address_prefixes = ["10.0.1.0/24"]
    service_endpoint = [
      { service = "Microsoft.KeyVault", locations = ["*"] },
      { service = "Microsoft.Storage", locations = ["*"] },
    ]
  }
}

variables {
  admin_pwd_or_keyvault_secret_id = "Plaintext-Test-Passw0rd!"
  azure_subscription_id           = "00000000-0000-0000-0000-000000000000"
  cluster_name                    = "CNQ-TEST"
  cluster_product_type            = "HOT"
  deployment_name                 = "cnq-test-01"
  location                        = "eastus2"
  node_count                      = 3
  resource_group_name             = "rg-qumulo-test"
  subnet_id                       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-network-rg/providers/Microsoft.Network/virtualNetworks/my-vnet/subnets/my-subnet"
  ssh_public_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-key-rg/providers/Microsoft.Compute/sshPublicKeys/my-key"
  vm_type                         = "Standard_L8s_v4"
}

run "default_is_disabled" {
  command = plan

  assert {
    condition     = length(qumulo_threat_detection_azure.neuralprotect) == 0 && output.neuralprotect_private_ip == null
    error_message = "NeuralProtect must not be provisioned unless np_provision is true."
  }
}

run "enabled" {
  command = plan

  variables {
    np_provision = true
  }

  assert {
    condition     = length(qumulo_threat_detection_azure.neuralprotect) == 1
    error_message = "np_provision = true must create exactly one appliance."
  }

  assert {
    condition     = qumulo_threat_detection_azure.neuralprotect[0].deletion_protection
    error_message = "The appliance must be protected by default."
  }

  assert {
    condition     = qumulo_threat_detection_azure.neuralprotect[0].allow_cidrs == null
    error_message = "allow_cidrs must stay unset: it opens every port, and the appliance has a public IP."
  }
}

run "cluster_allow_cidrs_does_not_open_the_appliance" {
  command = plan

  variables {
    np_provision = true
    allow_cidrs  = ["10.0.0.0/8", "203.0.113.0/24"]
  }

  assert {
    condition     = qumulo_threat_detection_azure.neuralprotect[0].allow_cidrs == null
    error_message = "The cluster's allow_cidrs must not reach the appliance."
  }
}

run "values_pass_through" {
  command = plan

  variables {
    np_provision           = true
    np_deletion_protection = false
    np_resource_group_name = "rg-protect"
    np_vm_type             = "Standard_D8as_v5"
    tags                   = { owner = "storage" }
  }

  assert {
    condition     = !qumulo_threat_detection_azure.neuralprotect[0].deletion_protection && qumulo_threat_detection_azure.neuralprotect[0].resource_group_name == "rg-protect" && qumulo_threat_detection_azure.neuralprotect[0].vm_type == "Standard_D8as_v5" && qumulo_threat_detection_azure.neuralprotect[0].tags["owner"] == "storage"
    error_message = "The np_* values and tags must reach the appliance."
  }
}

run "no_floating_ips_is_refused" {
  command = plan

  variables {
    np_provision      = true
    floating_ip_count = 0
  }

  expect_failures = [var.np_provision]
}

run "air_gapped_is_refused" {
  command = plan

  variables {
    np_provision = true
    air_gapped   = true
  }

  expect_failures = [var.np_provision]
}

run "the_cluster_resource_group_is_refused" {
  command = plan

  variables {
    np_provision           = true
    np_resource_group_name = "RG-Qumulo-Test"
  }

  expect_failures = [var.np_resource_group_name]
}

run "the_neuralsearch_resource_group_is_refused" {
  command = plan

  variables {
    np_provision           = true
    ns_provision           = true
    np_resource_group_name = "rg-qumulo-test-search"
  }

  expect_failures = [var.np_resource_group_name]
}

run "an_invalid_resource_group_name_is_refused" {
  command = plan

  variables {
    np_provision           = true
    np_resource_group_name = "ends-with-a-period."
  }

  expect_failures = [var.np_resource_group_name]
}
