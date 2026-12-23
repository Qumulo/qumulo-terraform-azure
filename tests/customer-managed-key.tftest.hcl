#Plan-only tests of key_vault_key_id, which passes straight to the cluster resource. Every provider is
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

run "unset_by_default" {
  command = plan

  assert {
    #The provider computes the attribute when it is unset, so the mock fills it in.
    condition     = var.key_vault_key_id == null && qumulo_filesystem_azure.cluster.key_vault_key_id != ""
    error_message = "key_vault_key_id must default to null, not to an empty string."
  }
}

run "key_reaches_the_cluster" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.key_vault_key_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key" && qumulo_filesystem_azure.cluster.key_vault_id == null
    error_message = "key_vault_key_id must reach the cluster unchanged, and must not touch key_vault_id."
  }
}

run "id_in_another_letter_case_is_accepted" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/my-keys-rg/providers/microsoft.keyvault/vaults/my-vault/keys/my-key"
  }
}

run "key_version_is_refused" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key/0123456789abcdef0123456789abcdef"
  }

  expect_failures = [var.key_vault_key_id]
}

run "key_url_is_refused" {
  command = plan

  variables {
    key_vault_key_id = "https://my-vault.vault.azure.net/keys/my-key"
  }

  expect_failures = [var.key_vault_key_id]
}

run "vault_id_is_refused" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault"
  }

  expect_failures = [var.key_vault_key_id]
}
