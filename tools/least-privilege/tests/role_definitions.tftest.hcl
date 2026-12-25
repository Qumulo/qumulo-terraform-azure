# Plan-only tests with mocked providers: no Azure access needed.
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
}

mock_provider "azapi" {
  override_during = plan

  mock_data "azapi_resource" {
    defaults = { output = { versioned_url = "https://my-vault.vault.azure.net/keys/my-key/0123456789abcdef0123456789abcdef" } }
  }
  mock_resource "azapi_resource" {
    defaults = {
      id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.Compute/diskEncryptionSets/cnq-rg-disk-encryption"
      identity = { principal_id = "66666666-7777-8888-9999-000000000000" }
    }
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

run "encryption_off_adds_nothing" {
  command = plan

  assert {
    condition = (
      length(azurerm_user_assigned_identity.storage_encryption) + length(azapi_resource.disk_encryption_set) + length(data.azapi_resource.encryption_key) == 0 &&
      length(azurerm_role_assignment.storage_encryption_key) + length(azurerm_role_assignment.disk_encryption_set_key) == 0 &&
      length(azurerm_role_definition.deployer_encryption) + length(azurerm_role_definition.deployer_encryption_key) + length(azurerm_role_assignment.deployer_encryption) + length(azurerm_role_assignment.deployer_encryption_key) == 0
    )
    error_message = "Without key_vault_key_id the module must create nothing for encryption."
  }

  assert {
    condition = (
      !contains(azurerm_role_definition.deployer[0].permissions[0].actions, "Microsoft.Compute/diskEncryptionSets/write") &&
      length(setintersection(keys(output.wrapper_tfvars), ["key_vault_key_id", "disk_encryption_set_id", "storage_encryption_identity_id"])) == 0 &&
      output.disk_encryption_set_id == null && output.storage_encryption_identity_id == null
    )
    error_message = "Without key_vault_key_id the Deployer role and the outputs must not change."
  }
}

run "encryption_makes_the_set_and_the_identity" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
  }

  assert {
    condition = (
      azapi_resource.disk_encryption_set[0].name == "cnq-rg-disk-encryption" &&
      azapi_resource.disk_encryption_set[0].parent_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg" &&
      azapi_resource.disk_encryption_set[0].location == "westus2"
    )
    error_message = "The set must be in the deployment resource group and the cluster's region."
  }

  assert {
    condition = azapi_resource.disk_encryption_set[0].body.properties == {
      encryptionType                    = "EncryptionAtRestWithCustomerKey"
      rotationToLatestKeyVersionEnabled = true
      activeKey                         = { keyUrl = "https://my-vault.vault.azure.net/keys/my-key/0123456789abcdef0123456789abcdef" }
    }
    error_message = "The set must use the key, with automatic rotation on."
  }

  assert {
    condition     = data.azapi_resource.encryption_key[0].resource_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    error_message = "The key's version must come from the management plane."
  }

  assert {
    condition = [for a in concat(azurerm_role_assignment.storage_encryption_key, values(azurerm_role_assignment.disk_encryption_set_key)) :
      "${a.principal_id} ${a.role_definition_name} ${a.scope}"
      ] == [for g in [
        "11111111-2222-3333-4444-555555555555 Key Vault Crypto Service Encryption User",
        "66666666-7777-8888-9999-000000000000 Key Vault Crypto Service Encryption User",
        "66666666-7777-8888-9999-000000000000 Reader",
    ] : "${g} /subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault"]
    error_message = "The storage identity needs the crypto role on the vault, and the set needs the crypto role and Reader."
  }

  assert {
    condition = (
      output.wrapper_tfvars.key_vault_key_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key" &&
      output.wrapper_tfvars.disk_encryption_set_id == azapi_resource.disk_encryption_set[0].id &&
      output.wrapper_tfvars.storage_encryption_identity_id == azurerm_user_assigned_identity.storage_encryption[0].id &&
      output.disk_encryption_set_id == azapi_resource.disk_encryption_set[0].id &&
      output.storage_encryption_identity_id == azurerm_user_assigned_identity.storage_encryption[0].id
    )
    error_message = "wrapper_tfvars and the outputs must carry the three values the wrapper needs."
  }
}

run "encryption_lets_the_deployer_only_read" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
  }

  assert {
    condition     = azurerm_role_assignment.deployer_encryption_key[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault" && azurerm_role_definition.deployer_encryption_key[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg"
    error_message = "The key role must be defined on the vault's resource group and assigned on the vault."
  }

  assert {
    condition = (
      toset(azurerm_role_definition.deployer_encryption_key[0].permissions[0].actions) == toset(["Microsoft.KeyVault/vaults/read", "Microsoft.KeyVault/vaults/keys/read"]) &&
      length(azurerm_role_definition.deployer_encryption_key[0].permissions[0].data_actions) == 0
    )
    error_message = "On the vault the deployer may only read the vault and the key."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_encryption) + length(azurerm_role_definition.deployer_encryption) == 0
    error_message = "The deployer must get no right to change the disk encryption set."
  }

  assert {
    condition = alltrue([
      for a in ["Microsoft.Compute/diskEncryptionSets/read", "Microsoft.ManagedIdentity/userAssignedIdentities/read", "Microsoft.ManagedIdentity/userAssignedIdentities/assign/action"] :
      contains(azurerm_role_definition.deployer[0].permissions[0].actions, a)
      ]) && !anytrue([
      for a in ["Microsoft.Compute/diskEncryptionSets/delete", "Microsoft.ManagedIdentity/userAssignedIdentities/delete"] :
      contains(azurerm_role_definition.deployer[0].permissions[0].actions, a)
    ])
    error_message = "The Deployer role must read the set, and read and assign the identity, but delete neither."
  }
}

run "disk_encryption_set_name_fits_azure" {
  command = plan

  variables {
    key_vault_key_id    = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    resource_group_name = "team.a_(prod)-${join("", [for i in range(70) : "x"])}"
  }

  assert {
    condition     = length(azapi_resource.disk_encryption_set[0].name) == 80 && startswith(azapi_resource.disk_encryption_set[0].name, "team-a_-prod--xxx") && endswith(azapi_resource.disk_encryption_set[0].name, "x-disk-encryption")
    error_message = "The set's name must fit Azure's limits for any resource group name."
  }
}

run "encryption_key_letter_case_does_not_reach_the_scopes" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/My-Keys-RG/providers/microsoft.keyvault/vaults/My-Vault/keys/my-key"
  }

  assert {
    condition = (
      alltrue([for a in concat(azurerm_role_assignment.deployer_encryption_key, azurerm_role_assignment.storage_encryption_key, values(azurerm_role_assignment.disk_encryption_set_key)) : a.scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault"]) &&
      endswith(azurerm_role_definition.deployer_encryption_key[0].scope, "/resourceGroups/my-keys-rg") &&
      data.azapi_resource.encryption_key[0].resource_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    )
    error_message = "The scopes must not depend on the letter case of the key ID, so that correcting it replaces nothing."
  }
}

run "adopted_encryption_leaves_the_set_to_the_provider" {
  command = plan

  variables {
    adopted_encryption = true
  }

  assert {
    condition = (
      length(azurerm_user_assigned_identity.storage_encryption) + length(azapi_resource.disk_encryption_set) + length(azurerm_role_assignment.storage_encryption_key) + length(azurerm_role_assignment.disk_encryption_set_key) + length(azurerm_role_assignment.deployer_encryption_key) == 0
    )
    error_message = "For an adopted cluster the module must make no identity, set, or grants on the vault."
  }

  assert {
    condition = (
      azurerm_role_assignment.deployer_encryption[0].scope == azurerm_role_assignment.deployer_resource_group.scope &&
      azurerm_role_assignment.deployer_encryption[0].principal_id == azurerm_role_assignment.deployer_resource_group.principal_id &&
      toset(azurerm_role_definition.deployer_encryption[0].permissions[0].actions) == toset([
        "Microsoft.Compute/diskEncryptionSets/read",
        "Microsoft.Compute/diskEncryptionSets/write",
        "Microsoft.Compute/diskEncryptionSets/delete",
      ])
    )
    error_message = "For an adopted cluster the deployer must be able to change and delete the set in the deployment resource group."
  }
}

run "adopted_encryption_outranks_the_key" {
  command = plan

  variables {
    adopted_encryption = true
    key_vault_key_id   = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
  }

  assert {
    condition = (
      length(azapi_resource.disk_encryption_set) + length(azurerm_user_assigned_identity.storage_encryption) + length(azurerm_role_assignment.deployer_encryption_key) == 0 &&
      length(azurerm_role_assignment.deployer_encryption) == 1 && !contains(keys(output.wrapper_tfvars), "key_vault_key_id")
    )
    error_message = "With adopted_encryption the key must make nothing, and must not reach the wrapper."
  }
}

run "adopted_encryption_with_a_persistent_storage_group" {
  command = plan

  variables {
    adopted_encryption                = true
    persistent_storage_resource_group = "cnq-storage-rg"
  }

  assert {
    condition = alltrue([
      for a in ["read", "assign/action"] :
      contains(azurerm_role_definition.deployer_storage[0].permissions[0].actions, "Microsoft.ManagedIdentity/userAssignedIdentities/${a}")
    ])
    error_message = "On the persistent-storage group the Deployer Storage role must read and assign the storage identity."
  }
}

run "supplied_roles_missing_the_key_role_refused" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    role_definitions = {
      deployer              = "aaaaaaaa-0000-0000-0000-000000000001"
      deployer_subscription = "aaaaaaaa-0000-0000-0000-000000000002"
      deployer_network      = "aaaaaaaa-0000-0000-0000-000000000003"
      subnet_join           = "aaaaaaaa-0000-0000-0000-000000000004"
      cluster_node          = "aaaaaaaa-0000-0000-0000-000000000005"
      deployer_encryption   = "aaaaaaaa-0000-0000-0000-000000000006"
      operator              = "aaaaaaaa-0000-0000-0000-000000000007"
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

run "supplied_roles_missing_the_adopted_role_refused" {
  command = plan

  variables {
    adopted_encryption = true
    role_definitions = {
      deployer                = "aaaaaaaa-0000-0000-0000-000000000001"
      deployer_subscription   = "aaaaaaaa-0000-0000-0000-000000000002"
      deployer_network        = "aaaaaaaa-0000-0000-0000-000000000003"
      subnet_join             = "aaaaaaaa-0000-0000-0000-000000000004"
      cluster_node            = "aaaaaaaa-0000-0000-0000-000000000005"
      deployer_encryption_key = "aaaaaaaa-0000-0000-0000-000000000006"
      operator                = "aaaaaaaa-0000-0000-0000-000000000007"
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

run "supplied_roles_are_used_for_encryption" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    role_definitions = {
      deployer                = "aaaaaaaa-0000-0000-0000-000000000001"
      deployer_subscription   = "aaaaaaaa-0000-0000-0000-000000000002"
      deployer_network        = "aaaaaaaa-0000-0000-0000-000000000003"
      subnet_join             = "aaaaaaaa-0000-0000-0000-000000000004"
      cluster_node            = "aaaaaaaa-0000-0000-0000-000000000005"
      deployer_encryption_key = "aaaaaaaa-0000-0000-0000-000000000006"
      operator                = "aaaaaaaa-0000-0000-0000-000000000007"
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
    condition     = length(azurerm_role_definition.deployer_encryption_key) == 0 && endswith(azurerm_role_assignment.deployer_encryption_key[0].role_definition_id, "/aaaaaaaa-0000-0000-0000-000000000006") && length(azapi_resource.disk_encryption_set) == 1
    error_message = "With shared roles the module must use the supplied key role and still make the set."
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
