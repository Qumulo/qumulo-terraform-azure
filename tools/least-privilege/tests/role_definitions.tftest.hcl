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
    condition     = length(azurerm_role_definition.deployer_encryption) + length(azurerm_role_definition.deployer_encryption_key) + length(azurerm_role_assignment.deployer_encryption) + length(azurerm_role_assignment.deployer_encryption_key) == 0
    error_message = "Without key_vault_key_id the module must create no encryption roles or assignments."
  }

  assert {
    condition     = !contains(azurerm_role_definition.deployer[0].permissions[0].actions, "Microsoft.Compute/diskEncryptionSets/write") && !contains(keys(output.wrapper_tfvars), "key_vault_key_id")
    error_message = "The encryption rights must stay out of the Deployer role."
  }
}

run "encryption_key_gets_its_own_grants" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
  }

  assert {
    condition     = azurerm_role_assignment.deployer_encryption_key[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault"
    error_message = "The key role must be assigned on the vault that holds the key."
  }

  assert {
    condition     = tolist(azurerm_role_definition.deployer_encryption_key[0].assignable_scopes) == tolist(["/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg"])
    error_message = "The key role must be defined on the vault's resource group."
  }

  assert {
    condition = alltrue([
      for s in ["e147488a-f6f5-4113-8e2d-b22465e65bf6", "acdd72a7-3385-48ef-bd42-f606fba81ae7", "roleAssignments/write", "roleAssignments/delete", "{'ServicePrincipal'}"] :
      strcontains(azurerm_role_assignment.deployer_encryption_key[0].condition, s)
    ]) && azurerm_role_assignment.deployer_encryption_key[0].condition_version == "2.0"
    error_message = "The deployer may only make the provider's two kinds of role assignment on the vault."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_encryption) == 1 && length(azurerm_role_definition.deployer_encryption[0].assignable_scopes) == 1 && output.wrapper_tfvars.key_vault_key_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    error_message = "The encryption role must be assigned on the deployment resource group only."
  }
}

run "encryption_with_a_persistent_storage_group" {
  command = plan

  variables {
    key_vault_key_id                  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    persistent_storage_resource_group = "cnq-storage-rg"
  }

  assert {
    condition = (
      length(azurerm_role_assignment.deployer_encryption) == 1 && alltrue([
        for a in ["read", "assign/action"] :
        contains(azurerm_role_definition.deployer_storage[0].permissions[0].actions, "Microsoft.ManagedIdentity/userAssignedIdentities/${a}")
      ])
    )
    error_message = "On the persistent-storage group the Deployer Storage role must read and assign the storage identity."
  }
}

run "encryption_roles_grant_exactly_what_the_provider_uses" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
  }

  assert {
    condition = toset(azurerm_role_definition.deployer_encryption[0].permissions[0].actions) == toset([
      "Microsoft.Compute/diskEncryptionSets/read",
      "Microsoft.Compute/diskEncryptionSets/write",
      "Microsoft.Compute/diskEncryptionSets/delete",
      "Microsoft.ManagedIdentity/userAssignedIdentities/delete",
    ])
    error_message = "The encryption role must hold exactly these actions."
  }

  #The encryption role leaves the other identity rights to the Deployer role, so both must reach the
  #same principal at the same scope.
  assert {
    condition = alltrue([
      for a in ["read", "write", "assign/action"] :
      contains(azurerm_role_definition.deployer[0].permissions[0].actions, "Microsoft.ManagedIdentity/userAssignedIdentities/${a}")
      ]) && (
      azurerm_role_assignment.deployer_resource_group.scope == azurerm_role_assignment.deployer_encryption[0].scope &&
      azurerm_role_assignment.deployer_resource_group.principal_id == azurerm_role_assignment.deployer_encryption[0].principal_id
    )
    error_message = "The Deployer role must read, create, and assign the storage identity, for the same principal and scope as the encryption role."
  }

  assert {
    condition = toset(azurerm_role_definition.deployer_encryption_key[0].permissions[0].actions) == toset([
      "Microsoft.KeyVault/vaults/read",
      "Microsoft.KeyVault/vaults/keys/read",
      "Microsoft.Authorization/roleAssignments/read",
      "Microsoft.Authorization/roleAssignments/write",
      "Microsoft.Authorization/roleAssignments/delete",
    ])
    error_message = "The encryption key role must hold exactly these actions."
  }
}

run "encryption_key_condition_cannot_be_turned_off" {
  command = plan

  variables {
    key_vault_key_id                    = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
    constrain_deployer_role_assignments = false
  }

  assert {
    condition     = azurerm_role_assignment.deployer_encryption_key[0].condition != null && azurerm_role_assignment.deployer_resource_group.condition == null
    error_message = "constrain_deployer_role_assignments must not open the key's vault."
  }
}

run "encryption_key_letter_case_does_not_reach_the_scopes" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/my-keys-rg/providers/microsoft.keyvault/vaults/my-vault/keys/my-key"
  }

  assert {
    condition     = azurerm_role_assignment.deployer_encryption_key[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault" && endswith(azurerm_role_definition.deployer_encryption_key[0].scope, "/resourceGroups/my-keys-rg")
    error_message = "The scopes must use Azure's letter case, so that correcting the key ID replaces nothing."
  }
}

run "supplied_roles_missing_encryption_refused" {
  command = plan

  variables {
    key_vault_key_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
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
