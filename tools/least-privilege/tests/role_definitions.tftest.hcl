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
