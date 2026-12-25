#Plan-only tests of key_vault_key_id, disk_encryption_set_id, and storage_encryption_identity_id, which
#pass straight to the cluster resource. Every provider is mocked, so no credentials or network access
#are needed.

mock_provider "azurerm" {}

mock_provider "azurerm" {
  alias = "dns"
}

mock_provider "azapi" {}
mock_provider "random" {}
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
    #The provider computes the attributes when they are unset, so the mock fills them in.
    condition = (
      var.key_vault_key_id == null && var.disk_encryption_set_id == null && var.storage_encryption_identity_id == null &&
      qumulo_filesystem_azure.cluster.key_vault_key_id != "" && qumulo_filesystem_azure.cluster.disk_encryption_set_id != "" && qumulo_filesystem_azure.cluster.storage_encryption_identity_id != ""
    )
    error_message = "The three values must default to null, not to an empty string."
  }
}

run "all_three_reach_the_cluster" {
  command = plan

  variables {
    key_vault_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
  }

  assert {
    condition = (
      qumulo_filesystem_azure.cluster.key_vault_key_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key" &&
      qumulo_filesystem_azure.cluster.disk_encryption_set_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set" &&
      qumulo_filesystem_azure.cluster.storage_encryption_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity" &&
      qumulo_filesystem_azure.cluster.key_vault_id == null
    )
    error_message = "The three values must reach the cluster unchanged, and must not touch key_vault_id."
  }
}

run "ids_in_another_letter_case_are_accepted" {
  command = plan

  variables {
    key_vault_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/my-keys-rg/providers/microsoft.keyvault/vaults/my-vault/keys/my-key"
    disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/rg-qumulo-test/providers/microsoft.compute/diskencryptionsets/my-set"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/rg-qumulo-test/providers/microsoft.managedidentity/userassignedidentities/my-storage-identity"
  }
}

run "key_alone_is_refused" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
  }

  expect_failures = [var.key_vault_key_id]
}

run "key_without_the_identity_is_refused" {
  command = plan

  variables {
    key_vault_key_id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    disk_encryption_set_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
  }

  expect_failures = [var.key_vault_key_id]
}

run "key_without_the_set_is_refused" {
  command = plan

  variables {
    key_vault_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
  }

  expect_failures = [var.key_vault_key_id]
}

run "set_and_identity_without_the_key_are_refused" {
  command = plan

  variables {
    disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
  }

  expect_failures = [var.key_vault_key_id]
}

run "set_alone_is_refused" {
  command = plan

  variables {
    disk_encryption_set_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
  }

  expect_failures = [var.key_vault_key_id]
}

run "identity_alone_is_refused" {
  command = plan

  variables {
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
  }

  expect_failures = [var.key_vault_key_id]
}

run "key_version_is_refused" {
  command = plan

  variables {
    key_vault_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key/0123456789abcdef0123456789abcdef"
    disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
  }

  expect_failures = [var.key_vault_key_id]
}

run "key_url_is_refused" {
  command = plan

  variables {
    key_vault_key_id               = "https://my-vault.vault.azure.net/keys/my-key"
    disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
  }

  expect_failures = [var.key_vault_key_id]
}

run "vault_id_is_refused" {
  command = plan

  variables {
    key_vault_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault"
    disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
  }

  expect_failures = [var.key_vault_key_id]
}

run "another_resource_as_the_set_is_refused" {
  command = plan

  variables {
    key_vault_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
  }

  expect_failures = [var.disk_encryption_set_id]
}

run "another_resource_as_the_identity_is_refused" {
  command = plan

  variables {
    key_vault_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
    storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo-test/providers/Microsoft.Compute/diskEncryptionSets/my-set"
  }

  expect_failures = [var.storage_encryption_identity_id]
}
