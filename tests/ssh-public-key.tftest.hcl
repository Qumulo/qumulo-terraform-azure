#Plan-only tests of where the SSH public key comes from. Every provider is mocked, so no
#credentials or network access are needed.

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
  vm_type                         = "Standard_L8s_v4"
}

run "secret_resource_id_reaches_the_cluster" {
  command = plan

  override_data {
    target          = module.secrets.data.azurerm_key_vault_secret.ssh_public_key
    override_during = plan
    values          = { value = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest ops@example.com\n" }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.ssh_public_key == "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest ops@example.com\n"
    error_message = "The key must match the file it was stored from, newline included, or NeuralSearch is replaced."
  }
}

run "secret_uri_reaches_the_cluster" {
  command = plan

  override_data {
    target          = module.secrets.data.azurerm_resources.by_vault_name_ssh
    override_during = plan
    values          = { resources = [{ id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv" }] }
  }

  override_data {
    target          = module.secrets.data.azurerm_key_vault_secret.ssh_public_key
    override_during = plan
    values          = { value = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest ops@example.com" }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "https://secrets-kv.vault.azure.net/secrets/node-key/0123456789abcdef0123456789abcdef"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.ssh_public_key == "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest ops@example.com"
    error_message = "The nodes must get the key from the secret the URI names."
  }
}

run "rsa_key_without_a_comment_is_accepted" {
  command = plan

  override_data {
    target          = module.secrets.data.azurerm_key_vault_secret.ssh_public_key
    override_during = plan
    values          = { value = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABtest==" }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.ssh_public_key == "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABtest=="
    error_message = "A key with no comment is a valid key."
  }
}

run "key_text_in_place_of_a_reference_is_refused" {
  command = plan

  variables {
    ssh_public_key_keyvault_secret_id = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest ops@example.com"
  }

  expect_failures = [var.ssh_public_key_keyvault_secret_id]
}

run "no_key_is_refused" {
  command = plan

  expect_failures = [var.ssh_public_key_id]
}

run "two_sources_are_refused" {
  command = plan

  override_data {
    target          = module.secrets.data.azurerm_key_vault_secret.ssh_public_key
    override_during = plan
    values          = { value = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest" }
  }

  variables {
    ssh_public_key_id                 = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-key-rg/providers/Microsoft.Compute/sshPublicKeys/my-key"
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  expect_failures = [var.ssh_public_key_id]
}
