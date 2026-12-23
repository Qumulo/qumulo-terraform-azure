# Plan-only tests with a mocked azurerm provider: no Azure access needed.
# Run from tools/least-privilege/role-definitions: terraform init -backend=false && terraform test

mock_provider "azurerm" {
  override_during = plan
}

variables {
  azure_subscription_id = "00000000-0000-0000-0000-000000000000"
  name_suffix           = "shared"
}

run "creates_every_role_with_known_ids" {
  command = plan

  assert {
    condition     = length(azurerm_role_definition.this) == 8
    error_message = "All eight roles must be created by default."
  }

  assert {
    condition     = azurerm_role_definition.this["operator"].name == "Qumulo CNQ Operator (shared)" && output.permissions["operator"].actions == tolist(["Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action"])
    error_message = "The Operator role holds only the boot-diagnostics read."
  }

  assert {
    condition     = azurerm_role_definition.this["deployer"].role_definition_id == uuidv5("url", "https://qumulo.com/cnq/least-privilege/00000000-0000-0000-0000-000000000000/deployer/shared")
    error_message = "Role definition IDs must be derived from subscription, role and suffix."
  }

  assert {
    condition     = azurerm_role_definition.this["deployer"].name == "Qumulo CNQ Deployer (shared)"
    error_message = "Role names carry the suffix."
  }

  assert {
    condition     = azurerm_role_definition.this["deployer"].assignable_scopes == tolist(["/subscriptions/00000000-0000-0000-0000-000000000000"])
    error_message = "The default assignable scope is the subscription."
  }
}

run "lock_actions_always_present" {
  command = plan

  assert {
    condition     = contains(output.permissions["deployer"].actions, "Microsoft.Authorization/locks/write") && contains(output.permissions["deployer"].actions, "Microsoft.Authorization/locks/delete")
    error_message = "The lock write and delete actions are always granted."
  }
}

run "management_group_scope_refused" {
  command = plan

  variables {
    assignable_scopes = ["/providers/Microsoft.Management/managementGroups/corp"]
  }

  expect_failures = [var.assignable_scopes]
}

run "unknown_role_refused" {
  command = plan

  variables {
    roles = ["deployer", "owner"]
  }

  expect_failures = [var.roles]
}
