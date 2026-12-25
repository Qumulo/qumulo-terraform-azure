# Plan-only tests with a mocked azurerm provider: no Azure access needed.
# Run from tools/least-privilege: terraform init -backend=false && terraform test

mock_provider "azurerm" {
  # Mocked values are known at plan time, so plan-only runs can check computed attributes.
  override_during = plan

  mock_resource "azurerm_user_assigned_identity" {
    defaults = {
      principal_id = "11111111-2222-3333-4444-555555555555"
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-deployer"
    }
  }
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg" }
  }
  mock_data "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-storage-rg" }
  }
  mock_data "azurerm_client_config" {
    defaults = { tenant_id = "00000000-0000-0000-0000-000000000000" }
  }
  mock_data "azurerm_key_vault" {
    defaults = { rbac_authorization_enabled = true }
  }
  mock_data "azurerm_resources" {
    defaults = { resources = [{ id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv" }] }
  }
}

mock_provider "azurerm" {
  alias = "node_identity"
}

mock_provider "azurerm" {
  alias = "provisioner_identity"
}

variables {
  azure_subscription_id = "00000000-0000-0000-0000-000000000000"
  location              = "westus2"
  resource_group_name   = "cnq-rg"
  subnet_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/cnq"
}

run "default_creates_its_own_roles" {
  command = plan

  assert {
    condition     = length(azurerm_role_definition.deployer) == 1 && length(azurerm_role_definition.cluster_node) == 1
    error_message = "Without role_definitions the module must create its own roles, as before."
  }

  assert {
    condition     = azurerm_role_definition.deployer[0].name == "Qumulo CNQ Deployer (cnq-rg)"
    error_message = "Role names must not change for existing users."
  }

  assert {
    condition     = contains(azurerm_role_definition.deployer[0].permissions[0].actions, "Microsoft.Compute/proximityPlacementGroups/read")
    error_message = "The Deployer role must carry the shared permission list."
  }
}

run "deployer_can_read_hook_and_provisioner_logs" {
  command = plan

  assert {
    condition = alltrue([for a in [
      "Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action",
      "Microsoft.Resources/subscriptions/resourceGroups/resources/read",
      "Microsoft.OperationalInsights/workspaces/query/read",
      "Microsoft.OperationalInsights/workspaces/query/*/read",
    ] : contains(azurerm_role_definition.deployer[0].permissions[0].actions, a)])
    error_message = "The Deployer role must grant the boot-diagnostics and resource-list reads (hook watch) and the Log Analytics query reads (get-provisioner-log)."
  }
}

run "operators_get_boot_diagnostics_role" {
  command = plan

  variables {
    operator_principal_ids = { alice = "99999999-0000-0000-0000-000000000001" }
  }

  assert {
    condition     = length(azurerm_role_definition.operator) == 1 && azurerm_role_definition.operator[0].name == "Qumulo CNQ Operator (cnq-rg)"
    error_message = "With operators the module must create the Qumulo CNQ Operator role."
  }

  assert {
    condition     = azurerm_role_definition.operator[0].permissions[0].actions == tolist(["Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action"])
    error_message = "The Operator role must hold only the boot-diagnostics read."
  }

  assert {
    condition     = length(azurerm_role_assignment.operator_boot_diagnostics) == 2 && contains(keys(azurerm_role_assignment.operator_boot_diagnostics), "99999999-0000-0000-0000-000000000001")
    error_message = "Every operator, including the executor, must be assigned the Operator role."
  }
}

run "no_operators_no_operator_role" {
  command = plan

  variables {
    grant_executor_operator_access = false
  }

  assert {
    condition     = length(azurerm_role_definition.operator) == 0 && length(azurerm_role_assignment.operator_boot_diagnostics) == 0
    error_message = "Without operators the module must create neither the Operator role nor its assignments."
  }
}

run "supplied_roles_without_operators_need_no_operator_role" {
  command = plan

  variables {
    grant_executor_operator_access = false
    role_definitions = {
      deployer              = "aaaaaaaa-0000-0000-0000-000000000001"
      deployer_subscription = "aaaaaaaa-0000-0000-0000-000000000002"
      deployer_network      = "aaaaaaaa-0000-0000-0000-000000000003"
      subnet_join           = "aaaaaaaa-0000-0000-0000-000000000004"
      cluster_node          = "aaaaaaaa-0000-0000-0000-000000000005"
    }
  }

  override_data {
    target = data.azurerm_role_definition.supplied
    values = {
      name        = "Shared"
      permissions = [{ actions = ["*"], not_actions = [], data_actions = ["*"], not_data_actions = [] }]
    }
  }

  assert {
    condition     = length(azurerm_role_assignment.operator_boot_diagnostics) == 0
    error_message = "Without operators no Operator role is needed or assigned."
  }
}

run "supplied_roles_missing_operator_refused" {
  command = plan

  variables {
    role_definitions = {
      deployer              = "aaaaaaaa-0000-0000-0000-000000000001"
      deployer_subscription = "aaaaaaaa-0000-0000-0000-000000000002"
      deployer_network      = "aaaaaaaa-0000-0000-0000-000000000003"
      subnet_join           = "aaaaaaaa-0000-0000-0000-000000000004"
      cluster_node          = "aaaaaaaa-0000-0000-0000-000000000005"
    }
  }

  override_data {
    target = data.azurerm_role_definition.supplied
    values = {
      name        = "Shared"
      permissions = [{ actions = ["*"], not_actions = [], data_actions = ["*"], not_data_actions = [] }]
    }
  }

  expect_failures = [var.role_definitions]
}

run "deployer_assignment_is_conditioned" {
  command = plan

  assert {
    condition     = azurerm_role_assignment.deployer_resource_group.condition_version == "2.0" && strcontains(azurerm_role_assignment.deployer_resource_group.condition, "516239f1-63e1-4d78-a4de-a74fb236a071")
    error_message = "The Deployer assignment must carry the role-assignment condition."
  }
}

run "supplied_roles_create_none" {
  command = plan

  variables {
    role_definitions = {
      deployer              = "aaaaaaaa-0000-0000-0000-000000000001"
      deployer_subscription = "aaaaaaaa-0000-0000-0000-000000000002"
      deployer_network      = "aaaaaaaa-0000-0000-0000-000000000003"
      subnet_join           = "aaaaaaaa-0000-0000-0000-000000000004"
      cluster_node          = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/AAAAAAAA-0000-0000-0000-000000000005"
      operator              = "aaaaaaaa-0000-0000-0000-000000000006"
    }
  }

  # The mocked data source grants everything, so the rights check passes.
  override_data {
    target = data.azurerm_role_definition.supplied
    values = {
      name        = "Shared"
      permissions = [{ actions = ["*"], not_actions = [], data_actions = ["*"], not_data_actions = [] }]
    }
  }

  assert {
    condition     = length(azurerm_role_definition.deployer) == 0 && length(azurerm_role_definition.cluster_node) == 0 && length(azurerm_role_definition.operator) == 0
    error_message = "With role_definitions the module must create no roles."
  }

  assert {
    condition     = alltrue([for a in azurerm_role_assignment.operator_boot_diagnostics : a.role_definition_id == "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/aaaaaaaa-0000-0000-0000-000000000006"]) && length(azurerm_role_assignment.operator_boot_diagnostics) == 1
    error_message = "Operators must be assigned the supplied operator role."
  }

  assert {
    condition     = azurerm_role_assignment.node_nics.role_definition_id == "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Authorization/roleDefinitions/aaaaaaaa-0000-0000-0000-000000000005"
    error_message = "A supplied resource ID must be normalised to the subscription-scoped form."
  }
}

run "supplied_roles_missing_storage_refused" {
  command = plan

  variables {
    persistent_storage_resource_group = "cnq-storage-rg"
    role_definitions = {
      deployer              = "aaaaaaaa-0000-0000-0000-000000000001"
      deployer_subscription = "aaaaaaaa-0000-0000-0000-000000000002"
      deployer_network      = "aaaaaaaa-0000-0000-0000-000000000003"
      subnet_join           = "aaaaaaaa-0000-0000-0000-000000000004"
      cluster_node          = "aaaaaaaa-0000-0000-0000-000000000005"
      operator              = "aaaaaaaa-0000-0000-0000-000000000006"
    }
  }

  override_data {
    target = data.azurerm_role_definition.supplied
    values = {
      name        = "Shared"
      permissions = [{ actions = ["*"], not_actions = [], data_actions = ["*"], not_data_actions = [] }]
    }
  }

  expect_failures = [var.role_definitions]
}

run "supplied_role_lacking_rights_refused" {
  command = plan

  variables {
    role_definitions = {
      deployer              = "aaaaaaaa-0000-0000-0000-000000000001"
      deployer_subscription = "aaaaaaaa-0000-0000-0000-000000000002"
      deployer_network      = "aaaaaaaa-0000-0000-0000-000000000003"
      subnet_join           = "aaaaaaaa-0000-0000-0000-000000000004"
      cluster_node          = "aaaaaaaa-0000-0000-0000-000000000005"
      operator              = "aaaaaaaa-0000-0000-0000-000000000006"
    }
  }

  # Grants Compute but excludes placement-group reads via NotActions.
  override_data {
    target = data.azurerm_role_definition.supplied
    values = {
      name        = "Too narrow"
      permissions = [{ actions = ["Microsoft.Compute/*"], not_actions = ["Microsoft.Compute/proximityPlacementGroups/*"], data_actions = [], not_data_actions = [] }]
    }
  }

  expect_failures = [data.azurerm_role_definition.supplied]
}

run "neuralsearch_off_adds_nothing" {
  command = plan

  assert {
    condition     = length(azurerm_resource_group.search) == 0 && length(azurerm_role_assignment.deployer_search) == 0 && length(azurerm_role_definition.deployer[0].assignable_scopes) == 1
    error_message = "Without ns_provision the module must not touch a search resource group."
  }
}

run "neuralsearch_grants_the_deployer_its_group" {
  command = plan

  variables {
    ns_provision = true
  }

  override_resource {
    target          = azurerm_resource_group.search
    override_during = plan
    values          = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg-search" }
  }

  assert {
    condition     = azurerm_resource_group.search[0].name == "cnq-rg-search"
    error_message = "The search resource group must have the provider's default name."
  }

  assert {
    condition     = endswith(azurerm_role_assignment.deployer_search[0].scope, "/cnq-rg-search") && azurerm_role_assignment.deployer_search[0].condition == azurerm_role_assignment.deployer_resource_group.condition
    error_message = "The deployer must hold its role on the search group under the same condition."
  }

  assert {
    condition     = length(azurerm_role_definition.deployer[0].assignable_scopes) == 2 && contains(azurerm_role_definition.deployer[0].permissions[0].actions, "Microsoft.Compute/virtualMachines/runCommand/action")
    error_message = "The Deployer role must be assignable on the search group and allow Run Command."
  }
}

run "neuralsearch_named_group_is_created_and_granted" {
  command = plan

  variables {
    ns_provision           = true
    ns_resource_group_name = "search-apps"
  }

  override_resource {
    target          = azurerm_resource_group.search
    override_during = plan
    values          = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/search-apps" }
  }

  assert {
    condition     = azurerm_resource_group.search[0].name == "search-apps" && endswith(azurerm_role_assignment.deployer_search[0].scope, "/search-apps")
    error_message = "The module must create the named search group and grant the deployer there."
  }

  assert {
    condition     = output.wrapper_tfvars.ns_resource_group_name == "search-apps"
    error_message = "The wrapper must be told the same group name."
  }
}

run "neuralsearch_existing_group_is_only_granted" {
  command = plan

  variables {
    ns_provision             = true
    ns_resource_group_name   = "search-apps"
    create_ns_resource_group = false
  }

  override_data {
    target = data.azurerm_resource_group.search
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/search-apps"
      location = "westus2"
    }
  }

  assert {
    condition     = length(azurerm_resource_group.deployment) == 1 && length(azurerm_resource_group.search) == 0 && data.azurerm_resource_group.search[0].name == "search-apps"
    error_message = "With create_ns_resource_group = false the module must read the named group, not create it."
  }

  assert {
    condition     = endswith(azurerm_role_assignment.deployer_search[0].scope, "/search-apps") && contains(azurerm_role_definition.deployer[0].assignable_scopes, "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/search-apps")
    error_message = "The deployer must be granted its role on the existing search group."
  }
}

run "neuralsearch_in_the_cluster_group_is_refused" {
  command = plan

  variables {
    ns_provision           = true
    ns_resource_group_name = "CNQ-RG"
  }

  expect_failures = [var.ns_resource_group_name]
}

run "neuralsearch_existing_group_in_another_region_is_refused" {
  command = plan

  variables {
    ns_provision             = true
    ns_resource_group_name   = "search-apps"
    create_ns_resource_group = false
  }

  override_data {
    target = data.azurerm_resource_group.search
    values = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/search-apps"
      location = "eastus"
    }
  }

  expect_failures = [data.azurerm_resource_group.search]
}

run "secret_resource_ids_are_granted_to_the_deployer" {
  command = plan

  variables {
    admin_pwd_or_keyvault_secret_id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/admin"
    nexus_api_token_or_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/nexus"
    ssh_public_key_id                     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.Compute/sshPublicKeys/cnq"
  }

  assert {
    condition = (
      azurerm_role_assignment.deployer_admin_password_secret[0].scope == var.admin_pwd_or_keyvault_secret_id &&
      azurerm_role_assignment.deployer_nexus_secret[0].scope == var.nexus_api_token_or_keyvault_secret_id &&
      azurerm_role_assignment.deployer_admin_password_secret[0].role_definition_name == "Key Vault Secrets User" &&
      azurerm_role_assignment.deployer_nexus_secret[0].role_definition_name == "Key Vault Secrets User"
    )
    error_message = "The deployer must be able to read the password and the token, and no other secret."
  }

  assert {
    condition = (
      toset(keys(azurerm_role_assignment.deployer_secret_vault_reader)) == toset(["/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv"]) &&
      azurerm_role_assignment.deployer_ssh_public_key[0].scope == var.ssh_public_key_id &&
      azurerm_role_assignment.deployer_ssh_public_key[0].role_definition_name == "Reader"
    )
    error_message = "The deployer must get Reader once on the shared vault, and Reader on the SSH key."
  }

  assert {
    condition     = length(data.azurerm_resources.secret_vault) == 0
    error_message = "A resource ID needs no vault lookup."
  }
}

run "secret_uris_find_their_vault" {
  command = plan

  variables {
    admin_pwd_or_keyvault_secret_id       = "https://Secrets-kv.vault.azure.net/secrets/admin/0123456789abcdef0123456789abcdef/"
    nexus_api_token_or_keyvault_secret_id = "https://secrets-kv.vault.azure.net/secrets/nexus"
  }

  assert {
    condition     = keys(data.azurerm_resources.secret_vault) == ["secrets-kv"]
    error_message = "Two secrets in one vault need one lookup."
  }

  assert {
    condition = (
      azurerm_role_assignment.deployer_admin_password_secret[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/admin" &&
      azurerm_role_assignment.deployer_nexus_secret[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/nexus" &&
      length(azurerm_role_assignment.deployer_secret_vault_reader) == 1
    )
    error_message = "The grants must be on the two secrets in the vault that was found, without their version."
  }
}

run "secret_uri_with_a_vault_id_needs_no_lookup" {
  command = plan

  variables {
    nexus_api_token_or_keyvault_secret_id = "https://other-kv.vault.azure.net/secrets/nexus"
    nexus_key_vault_id                    = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/other-kv"
  }

  assert {
    condition     = length(data.azurerm_resources.secret_vault) == 0 && azurerm_role_assignment.deployer_nexus_secret[0].scope == var.nexus_key_vault_id
    error_message = "With nexus_key_vault_id the grant must stay on that vault, as before."
  }
}

run "secret_uri_of_an_unknown_vault_is_refused" {
  command = plan

  override_data {
    target = data.azurerm_resources.secret_vault
    values = { resources = [] }
  }

  variables {
    nexus_api_token_or_keyvault_secret_id = "https://missing-kv.vault.azure.net/secrets/nexus"
  }

  expect_failures = [data.azurerm_resources.secret_vault]
}

run "vaults_with_access_policies_get_one_policy" {
  command = plan

  override_data {
    target = data.azurerm_key_vault.admin_password
    values = { rbac_authorization_enabled = false }
  }
  override_data {
    target = data.azurerm_key_vault.nexus
    values = { rbac_authorization_enabled = false }
  }

  variables {
    admin_pwd_or_keyvault_secret_id       = "https://secrets-kv.vault.azure.net/secrets/admin"
    nexus_api_token_or_keyvault_secret_id = "https://secrets-kv.vault.azure.net/secrets/nexus"
  }

  assert {
    condition = (
      length(azurerm_key_vault_access_policy.deployer_admin_password_secret) == 1 &&
      length(azurerm_key_vault_access_policy.deployer_nexus_secret) == 0 &&
      length(azurerm_role_assignment.deployer_admin_password_secret) + length(azurerm_role_assignment.deployer_nexus_secret) == 0
    )
    error_message = "Two secrets in one vault with access policies need one Get policy and no secret role."
  }
}

run "plain_text_secrets_grant_nothing" {
  command = plan

  variables {
    admin_pwd_or_keyvault_secret_id       = "not-a-real-password"
    nexus_api_token_or_keyvault_secret_id = "not-a-real-token"
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_admin_password_secret) + length(azurerm_role_assignment.deployer_nexus_secret) + length(azurerm_role_assignment.deployer_secret_vault_reader) == 0
    error_message = "Plain text needs no grant."
  }
}

run "letter_case_does_not_double_a_vault" {
  command = plan

  variables {
    admin_pwd_or_keyvault_secret_id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Secrets-RG/providers/Microsoft.KeyVault/vaults/Secrets-KV/secrets/shared"
    nexus_api_token_or_keyvault_secret_id = "https://secrets-kv.vault.azure.net/secrets/shared"
  }

  assert {
    condition = (
      length(azurerm_role_assignment.deployer_secret_vault_reader) == 1 &&
      length(azurerm_role_assignment.deployer_admin_password_secret) == 1 &&
      length(azurerm_role_assignment.deployer_nexus_secret) == 0
    )
    error_message = "Azure refuses a second identical role assignment, and it ignores letter case in the scope."
  }
}

run "ssh_public_key_secret_is_granted" {
  command = plan

  variables {
    ssh_public_key_keyvault_secret_id = "https://secrets-kv.vault.azure.net/secrets/node-key/0123456789abcdef0123456789abcdef"
  }

  assert {
    condition = (
      azurerm_role_assignment.deployer_ssh_public_key_secret[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key" &&
      azurerm_role_assignment.deployer_ssh_public_key_secret[0].role_definition_name == "Key Vault Secrets User" &&
      length(azurerm_key_vault_access_policy.deployer_ssh_public_key_secret) == 0 &&
      keys(azurerm_role_assignment.deployer_secret_vault_reader) == ["/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv"]
    )
    error_message = "The deployer needs read access to the key's secret and Reader on its vault."
  }

  assert {
    condition     = output.wrapper_tfvars.ssh_public_key_keyvault_secret_id == var.ssh_public_key_keyvault_secret_id
    error_message = "The wrapper needs the same setting."
  }
}

run "one_secret_for_all_is_granted_once" {
  command = plan

  variables {
    admin_pwd_or_keyvault_secret_id   = "https://secrets-kv.vault.azure.net/secrets/shared"
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Secrets-RG/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/shared"
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_admin_password_secret) == 1 && length(azurerm_role_assignment.deployer_ssh_public_key_secret) == 0 && length(azurerm_role_assignment.deployer_secret_vault_reader) == 1
    error_message = "Azure refuses a second identical role assignment."
  }
}

run "ssh_public_key_vault_with_access_policies" {
  command = plan

  override_data {
    target = data.azurerm_key_vault.ssh_public_key
    values = { rbac_authorization_enabled = false }
  }

  variables {
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  assert {
    condition     = length(azurerm_key_vault_access_policy.deployer_ssh_public_key_secret) == 1 && length(azurerm_role_assignment.deployer_ssh_public_key_secret) == 0
    error_message = "A vault with access policies needs a Get policy and no secret role."
  }
}

run "ssh_public_key_in_the_cluster_vault_needs_no_second_policy" {
  command = plan

  override_data {
    target = data.azurerm_key_vault.ssh_public_key
    values = { rbac_authorization_enabled = false }
  }

  override_data {
    target = data.azurerm_key_vault.customer
    values = { rbac_authorization_enabled = false }
  }

  variables {
    key_vault_id                      = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv"
    ssh_public_key_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/node-key"
  }

  assert {
    condition     = length(azurerm_key_vault_access_policy.deployer_customer_key_vault) == 1 && length(azurerm_key_vault_access_policy.deployer_ssh_public_key_secret) == 0
    error_message = "A vault takes one access policy per principal, and the cluster vault's already grants Get."
  }
}

run "secrets_in_the_cluster_vault_need_no_second_policy" {
  command = plan

  override_data {
    target = data.azurerm_key_vault.customer
    values = { rbac_authorization_enabled = false }
  }
  override_data {
    target = data.azurerm_key_vault.admin_password
    values = { rbac_authorization_enabled = false }
  }
  override_data {
    target = data.azurerm_key_vault.nexus
    values = { rbac_authorization_enabled = false }
  }

  variables {
    key_vault_id                          = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv"
    admin_pwd_or_keyvault_secret_id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/secrets-rg/providers/Microsoft.KeyVault/vaults/secrets-kv/secrets/admin"
    nexus_api_token_or_keyvault_secret_id = "https://Secrets-KV.vault.azure.net/secrets/nexus"
  }

  assert {
    condition = (
      length(azurerm_key_vault_access_policy.deployer_customer_key_vault) == 1 &&
      length(azurerm_key_vault_access_policy.deployer_admin_password_secret) == 0 &&
      length(azurerm_key_vault_access_policy.deployer_nexus_secret) == 0
    )
    error_message = "Azure allows one access policy per principal and vault, and the cluster vault's already grants Get."
  }
}

run "provider_registered_zones_are_granted" {
  command = plan

  variables {
    deployer_principal_id              = "99999999-0000-0000-0000-000000000002"
    private_link_keyvault_dns_zone_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
    private_link_appconfig_dns_zone_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.azconfig.io"
  }

  assert {
    condition = toset([for a in values(azurerm_role_assignment.deployer_private_dns) : a.scope]) == toset([
      var.private_link_keyvault_dns_zone_id,
      var.private_link_appconfig_dns_zone_id,
    ]) && length(azurerm_role_assignment.deployer_private_dns) == 2
    error_message = "The deployer needs one assignment on each zone the provider registers an endpoint in, and on no other zone."
  }

  assert {
    condition     = alltrue([for a in values(azurerm_role_assignment.deployer_private_dns) : a.role_definition_name == "Private DNS Zone Contributor"])
    error_message = "The role on the zones must be Private DNS Zone Contributor."
  }

  assert {
    condition     = alltrue([for a in values(azurerm_role_assignment.deployer_private_dns) : a.principal_id == var.deployer_principal_id])
    error_message = "The role on the zones must go to the deployer."
  }
}

run "no_zones_no_zone_role" {
  command = plan

  assert {
    condition     = length(azurerm_role_assignment.deployer_private_dns) == 0
    error_message = "Without a zone ID the deployer must get no role on a DNS zone."
  }
}
