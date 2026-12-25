#Plan-only tests of what modules/secrets refuses as an SSH public key. They run the module
#directly, because a test can't expect a failure inside a child module. Every provider is mocked.

mock_provider "azurerm" {}

variables {
  admin_pwd_or_keyvault_secret_id = "Plaintext-Test-Passw0rd!"
}

run "private_key_is_refused" {
  command = plan

  module {
    source = "./modules/secrets"
  }

  override_data {
    target          = data.azurerm_key_vault_secret.ssh_public_key
    override_during = plan
    values          = { value = "-----BEGIN OPENSSH PRIVATE KEY-----\nnot-a-real-key\n-----END OPENSSH PRIVATE KEY-----\n" }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  expect_failures = [data.azurerm_key_vault_secret.ssh_public_key]
}

run "two_keys_are_refused" {
  command = plan

  module {
    source = "./modules/secrets"
  }

  override_data {
    target          = data.azurerm_key_vault_secret.ssh_public_key
    override_during = plan
    values          = { value = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest ops@example.com\nssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest ops@example.com\n" }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  expect_failures = [data.azurerm_key_vault_secret.ssh_public_key]
}

run "unknown_vault_is_refused" {
  command = plan

  module {
    source = "./modules/secrets"
  }

  override_data {
    target          = data.azurerm_resources.by_vault_name_ssh
    override_during = plan
    values          = { resources = [] }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "https://no-such-kv.vault.azure.net/secrets/node-key"
  }

  expect_failures = [data.azurerm_resources.by_vault_name_ssh]
}

run "private_key_after_a_public_key_is_refused" {
  command = plan

  module {
    source = "./modules/secrets"
  }

  override_data {
    target          = data.azurerm_key_vault_secret.ssh_public_key
    override_during = plan
    values          = { value = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest -----BEGIN OPENSSH PRIVATE KEY----- not-a-real-key" }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  expect_failures = [data.azurerm_key_vault_secret.ssh_public_key]
}

run "wrong_type_label_is_refused" {
  command = plan

  module {
    source = "./modules/secrets"
  }

  override_data {
    target          = data.azurerm_key_vault_secret.ssh_public_key
    override_during = plan
    values          = { value = "ssh-rsa AAAAC3NzaC1lZDI1NTE5AAAAItest" }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  expect_failures = [data.azurerm_key_vault_secret.ssh_public_key]
}
