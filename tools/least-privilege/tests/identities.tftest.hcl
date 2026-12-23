# Which identities the module creates, looks up and grants. Mocked azurerm provider: no Azure access.
# Identities the module creates have a principal ID that starts with 1; the ones it looks up have
# aaaaaaaa (node) and bbbbbbbb (provisioner). The second provider, "later", stands for a later run: an
# identity or a grant made anew under it shows a 2, one that was kept still shows its 1.

mock_provider "azurerm" {
  mock_resource "azurerm_user_assigned_identity" {
    defaults = {
      principal_id = "11111111-0000-0000-0000-000000000001"
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
    }
  }
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg" }
  }
  mock_data "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg" }
  }
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "cccccccc-0000-0000-0000-00000000000c"
      object_id = "dddddddd-0000-0000-0000-00000000000d"
    }
  }
  mock_resource "azurerm_role_assignment" {
    defaults = { name = "11111111-1111-1111-1111-111111111111" }
  }
}

mock_provider "azurerm" {
  alias           = "later"
  override_during = plan

  mock_resource "azurerm_user_assigned_identity" {
    defaults = {
      principal_id = "22222222-0000-0000-0000-000000000002"
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
    }
  }
  mock_resource "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg" }
  }
  mock_data "azurerm_resource_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg" }
  }
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id = "cccccccc-0000-0000-0000-00000000000c"
      object_id = "dddddddd-0000-0000-0000-00000000000d"
    }
  }
  mock_resource "azurerm_role_assignment" {
    defaults = { name = "22222222-2222-2222-2222-222222222222" }
  }
}

mock_provider "azurerm" {
  alias           = "node_identity"
  override_during = plan

  mock_data "azurerm_user_assigned_identity" {
    defaults = {
      principal_id = "aaaaaaaa-0000-0000-0000-00000000000a"
      id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    }
  }
}

mock_provider "azurerm" {
  alias           = "provisioner_identity"
  override_during = plan

  mock_data "azurerm_user_assigned_identity" {
    defaults = {
      principal_id = "bbbbbbbb-0000-0000-0000-00000000000b"
      id           = "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner"
    }
  }
}

variables {
  azure_subscription_id = "00000000-0000-0000-0000-000000000000"
  location              = "westus2"
  resource_group_name   = "cnq-rg"
  subnet_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/vnet/subnets/cnq"
}

run "first_apply_creates_both" {
  command = apply

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 1 && azurerm_user_assigned_identity.cluster_node[0].name == "cnq-rg-node" && azurerm_user_assigned_identity.provisioner[0].name == "cnq-rg-provisioner"
    error_message = "With neither ID set the module creates both identities, as before."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0], azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.principal_id == "11111111-0000-0000-0000-000000000001"])
    error_message = "The created identities hold every grant."
  }
}

run "second_run_keeps_everything" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Both identities the cluster uses must stay managed here."
  }

  assert {
    condition     = azurerm_user_assigned_identity.cluster_node[0].principal_id == "11111111-0000-0000-0000-000000000001" && azurerm_user_assigned_identity.provisioner[0].principal_id == "11111111-0000-0000-0000-000000000001"
    error_message = "The identities must not be replaced."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0], azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.name == "11111111-1111-1111-1111-111111111111"])
    error_message = "No grant may be replaced."
  }

  assert {
    condition     = length(data.azurerm_user_assigned_identity.cluster_node) == 0 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "The module's own identities are not looked up."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 0
    error_message = "The Deployer role already covers identities in the deployment resource group."
  }
}

run "own_identities_pasted_in_are_kept" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-provisioner"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Both identities the cluster uses must stay managed here."
  }

  assert {
    condition     = azurerm_user_assigned_identity.cluster_node[0].principal_id == "11111111-0000-0000-0000-000000000001" && azurerm_user_assigned_identity.provisioner[0].principal_id == "11111111-0000-0000-0000-000000000001"
    error_message = "The identities must not be replaced."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0], azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.name == "11111111-1111-1111-1111-111111111111"])
    error_message = "No grant may be replaced."
  }

  assert {
    condition     = length(data.azurerm_user_assigned_identity.cluster_node) == 0 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "The module's own identities are not looked up."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 0
    error_message = "The Deployer role already covers identities in the deployment resource group."
  }

  assert {
    condition     = output.cluster_node_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node" && output.provisioner_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-provisioner" && output.wrapper_tfvars.cluster_node_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node" && output.wrapper_tfvars.provisioner_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-provisioner"
    error_message = "The outputs return the IDs in use."
  }
}

run "own_identities_in_another_letter_case_are_kept" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/CNQ-RG/providers/Microsoft.ManagedIdentity/userAssignedIdentities/Cnq-Rg-Node"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-provisioner"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Both identities the cluster uses must stay managed here."
  }

  assert {
    condition     = azurerm_user_assigned_identity.cluster_node[0].principal_id == "11111111-0000-0000-0000-000000000001" && azurerm_user_assigned_identity.provisioner[0].principal_id == "11111111-0000-0000-0000-000000000001"
    error_message = "The identities must not be replaced."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0], azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.name == "11111111-1111-1111-1111-111111111111"])
    error_message = "No grant may be replaced."
  }

  assert {
    condition     = length(data.azurerm_user_assigned_identity.cluster_node) == 0 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "The module's own identities are not looked up."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 0
    error_message = "The Deployer role already covers identities in the deployment resource group."
  }

  assert {
    condition     = output.cluster_node_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/CNQ-RG/providers/Microsoft.ManagedIdentity/userAssignedIdentities/Cnq-Rg-Node" && output.provisioner_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-provisioner" && output.wrapper_tfvars.cluster_node_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourcegroups/CNQ-RG/providers/Microsoft.ManagedIdentity/userAssignedIdentities/Cnq-Rg-Node" && output.wrapper_tfvars.provisioner_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/Cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-provisioner"
    error_message = "The outputs keep the letter case given: the cluster's setting is compared exactly."
  }
}

run "only_one_own_identity_pasted_in" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Both identities the cluster uses must stay managed here."
  }

  assert {
    condition     = azurerm_user_assigned_identity.cluster_node[0].principal_id == "11111111-0000-0000-0000-000000000001" && azurerm_user_assigned_identity.provisioner[0].principal_id == "11111111-0000-0000-0000-000000000001"
    error_message = "The identities must not be replaced."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0], azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.name == "11111111-1111-1111-1111-111111111111"])
    error_message = "No grant may be replaced."
  }

  assert {
    condition     = length(data.azurerm_user_assigned_identity.cluster_node) == 0 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "The module's own identities are not looked up."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 0
    error_message = "The Deployer role already covers identities in the deployment resource group."
  }
}

run "empty_strings_are_like_unset" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = ""
    provisioner_identity_id  = ""
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Both identities the cluster uses must stay managed here."
  }

  assert {
    condition     = azurerm_user_assigned_identity.cluster_node[0].principal_id == "11111111-0000-0000-0000-000000000001" && azurerm_user_assigned_identity.provisioner[0].principal_id == "11111111-0000-0000-0000-000000000001"
    error_message = "The identities must not be replaced."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0], azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.name == "11111111-1111-1111-1111-111111111111"])
    error_message = "No grant may be replaced."
  }

  assert {
    condition     = length(data.azurerm_user_assigned_identity.cluster_node) == 0 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "The module's own identities are not looked up."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 0
    error_message = "The Deployer role already covers identities in the deployment resource group."
  }
}

run "own_identities_kept_with_a_name_suffix" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-provisioner"
    name_suffix              = "east"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Both identities the cluster uses must stay managed here."
  }

  assert {
    condition     = azurerm_user_assigned_identity.cluster_node[0].principal_id == "11111111-0000-0000-0000-000000000001" && azurerm_user_assigned_identity.provisioner[0].principal_id == "11111111-0000-0000-0000-000000000001"
    error_message = "The identities must not be replaced."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0], azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.name == "11111111-1111-1111-1111-111111111111"])
    error_message = "No grant may be replaced."
  }

  assert {
    condition     = length(data.azurerm_user_assigned_identity.cluster_node) == 0 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "The module's own identities are not looked up."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 0
    error_message = "The Deployer role already covers identities in the deployment resource group."
  }
}

run "node_identity_only" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 0 && length(azurerm_user_assigned_identity.provisioner) == 1 && length(data.azurerm_user_assigned_identity.cluster_node) == 1 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "Only the provisioner identity is created."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0]] : a.principal_id == "aaaaaaaa-0000-0000-0000-00000000000a"]) && alltrue([for a in [azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.principal_id == "11111111-0000-0000-0000-000000000001"])
    error_message = "Each identity holds its own grants."
  }

  assert {
    condition     = output.cluster_node_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node" && output.provisioner_identity_id == azurerm_user_assigned_identity.provisioner[0].id
    error_message = "The outputs return the given and the created ID."
  }
}

run "provisioner_identity_only" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    provisioner_identity_id = "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 0 && length(data.azurerm_user_assigned_identity.cluster_node) == 0 && length(data.azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Only the node identity is created."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0]] : a.principal_id == "11111111-0000-0000-0000-000000000001"]) && alltrue([for a in [azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.principal_id == "bbbbbbbb-0000-0000-0000-00000000000b"])
    error_message = "Each identity holds its own grants."
  }

  assert {
    condition     = output.provisioner_identity_id == "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner" && output.cluster_node_identity_id == azurerm_user_assigned_identity.cluster_node[0].id
    error_message = "The outputs return the given and the created ID."
  }
}

run "two_identities_elsewhere" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    provisioner_identity_id  = "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 0 && length(azurerm_user_assigned_identity.provisioner) == 0 && length(data.azurerm_user_assigned_identity.cluster_node) == 1 && length(data.azurerm_user_assigned_identity.provisioner) == 1
    error_message = "No identity is created."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0]] : a.principal_id == "aaaaaaaa-0000-0000-0000-00000000000a"]) && alltrue([for a in [azurerm_role_assignment.provisioner_appconfig_data_owner, azurerm_role_assignment.provisioner_reader, azurerm_role_assignment.provisioner_key_vault_secrets[0]] : a.principal_id == "bbbbbbbb-0000-0000-0000-00000000000b"])
    error_message = "The given identities hold the grants."
  }

  assert {
    condition     = data.azurerm_user_assigned_identity.cluster_node[0].resource_group_name == "id-rg" && data.azurerm_user_assigned_identity.cluster_node[0].name == "my-node" && data.azurerm_user_assigned_identity.provisioner[0].name == "my-provisioner"
    error_message = "Each identity is looked up by the name and group in its ID."
  }

  assert {
    condition     = tomap({ for k, a in azurerm_role_assignment.deployer_cluster_identity : k => a.scope }) == tomap({ cluster_node = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node", provisioner = "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner" }) && alltrue([for a in azurerm_role_assignment.deployer_cluster_identity : a.role_definition_name == "Managed Identity Operator"])
    error_message = "The deployer must be able to attach identities that live elsewhere."
  }

  assert {
    condition     = output.cluster_node_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node" && output.provisioner_identity_id == "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner" && output.wrapper_tfvars.cluster_node_identity_id == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node" && output.wrapper_tfvars.provisioner_identity_id == "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner"
    error_message = "The outputs return the IDs given."
  }

  assert {
    condition     = !strcontains(azurerm_role_assignment.deployer_resource_group.condition, "aaaaaaaa-0000-0000-0000-00000000000a") && !strcontains(azurerm_role_assignment.deployer_resource_group.condition, "bbbbbbbb-0000-0000-0000-00000000000b")
    error_message = "The deployer's condition must not name the cluster's identities."
  }
}

run "one_identity_in_both_roles" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/ID-RG/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    create_resource_group    = false
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 0 && length(azurerm_user_assigned_identity.provisioner) == 0
    error_message = "No identity is created."
  }

  assert {
    condition     = alltrue([for a in [azurerm_role_assignment.node_nics, azurerm_role_assignment.node_subnet_join, azurerm_role_assignment.node_blob_reader, azurerm_role_assignment.node_key_vault_secrets[0]] : a.principal_id == "aaaaaaaa-0000-0000-0000-00000000000a"])
    error_message = "The identity holds the node grants."
  }

  assert {
    condition     = azurerm_role_assignment.provisioner_reader.principal_id == "bbbbbbbb-0000-0000-0000-00000000000b" && azurerm_role_assignment.provisioner_appconfig_data_owner.principal_id == "bbbbbbbb-0000-0000-0000-00000000000b"
    error_message = "The identity holds the provisioner grants."
  }

  assert {
    condition     = length(azurerm_role_assignment.provisioner_key_vault_secrets) == 0
    error_message = "Azure refuses the same role twice for one principal and scope."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 1
    error_message = "One identity needs one deployer grant."
  }
}

run "own_node_identity_in_both_roles" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 0 && length(data.azurerm_user_assigned_identity.cluster_node) == 0 && length(data.azurerm_user_assigned_identity.provisioner) == 1
    error_message = "The unused identity is not kept."
  }

  assert {
    condition     = length(azurerm_role_assignment.provisioner_key_vault_secrets) == 0 && azurerm_role_assignment.provisioner_reader.principal_id == "bbbbbbbb-0000-0000-0000-00000000000b"
    error_message = "The one identity holds both sets of grants, each once."
  }
}

run "own_identities_swapped" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-provisioner"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 1 && length(azurerm_user_assigned_identity.provisioner) == 1 && length(data.azurerm_user_assigned_identity.cluster_node) == 1 && length(data.azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Both identities are in use and stay."
  }
}

run "identity_of_your_own_in_the_deployment_group" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/mine"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/CNQ-RG/providers/Microsoft.ManagedIdentity/userAssignedIdentities/mine-too"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 0 && length(azurerm_user_assigned_identity.provisioner) == 0 && length(data.azurerm_user_assigned_identity.cluster_node) == 1 && length(data.azurerm_user_assigned_identity.provisioner) == 1
    error_message = "Identities with other names are looked up."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 0
    error_message = "The Deployer role covers the group."
  }
}

run "own_name_in_another_group_is_not_ours" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 0 && length(azurerm_user_assigned_identity.provisioner) == 1 && length(data.azurerm_user_assigned_identity.cluster_node) == 1 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "The resource group is part of the comparison."
  }
}

run "own_name_in_another_subscription_is_not_ours" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/cnq-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-rg-node"
  }

  assert {
    condition     = length(azurerm_user_assigned_identity.cluster_node) == 0 && length(azurerm_user_assigned_identity.provisioner) == 1 && length(data.azurerm_user_assigned_identity.cluster_node) == 1 && length(data.azurerm_user_assigned_identity.provisioner) == 0
    error_message = "The subscription is part of the comparison."
  }

  assert {
    condition     = length(azurerm_role_assignment.deployer_cluster_identity) == 1
    error_message = "The Deployer role does not reach another subscription."
  }
}

run "rbac_vault_two_identities" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    provisioner_identity_id  = "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner"
    key_vault_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vaults/providers/Microsoft.KeyVault/vaults/cnq-vault"
  }

  override_data {
    target          = data.azurerm_key_vault.customer
    override_during = plan
    values          = { rbac_authorization_enabled = true }
  }

  assert {
    condition     = azurerm_role_assignment.node_key_vault_secrets[0].principal_id == "aaaaaaaa-0000-0000-0000-00000000000a" && azurerm_role_assignment.provisioner_key_vault_secrets[0].principal_id == "bbbbbbbb-0000-0000-0000-00000000000b" && azurerm_role_assignment.node_key_vault_secrets[0].scope == "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vaults/providers/Microsoft.KeyVault/vaults/cnq-vault"
    error_message = "Each identity reads secrets in the given vault."
  }
}

run "rbac_vault_one_identity" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    key_vault_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vaults/providers/Microsoft.KeyVault/vaults/cnq-vault"
  }

  override_data {
    target          = data.azurerm_key_vault.customer
    override_during = plan
    values          = { rbac_authorization_enabled = true }
  }

  assert {
    condition     = length(azurerm_role_assignment.node_key_vault_secrets) == 1 && length(azurerm_role_assignment.provisioner_key_vault_secrets) == 0 && length(azurerm_key_vault_access_policy.provisioner_key_vault_secrets) == 0
    error_message = "One identity gets the vault role once."
  }
}

run "access_policy_vault_two_identities" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    provisioner_identity_id  = "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner"
    key_vault_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vaults/providers/Microsoft.KeyVault/vaults/cnq-vault"
  }

  override_data {
    target          = data.azurerm_key_vault.customer
    override_during = plan
    values          = { rbac_authorization_enabled = false }
  }

  assert {
    condition     = azurerm_key_vault_access_policy.node_key_vault_secrets[0].object_id == "aaaaaaaa-0000-0000-0000-00000000000a" && azurerm_key_vault_access_policy.provisioner_key_vault_secrets[0].object_id == "bbbbbbbb-0000-0000-0000-00000000000b" && length(azurerm_role_assignment.node_key_vault_secrets) == 0 && length(azurerm_role_assignment.provisioner_key_vault_secrets) == 0
    error_message = "Each identity gets an access policy."
  }
}

run "access_policy_vault_one_identity" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    provisioner_identity_id  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    key_vault_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/vaults/providers/Microsoft.KeyVault/vaults/cnq-vault"
  }

  override_data {
    target          = data.azurerm_key_vault.customer
    override_during = plan
    values          = { rbac_authorization_enabled = false }
  }

  assert {
    condition     = length(azurerm_key_vault_access_policy.node_key_vault_secrets) == 1 && length(azurerm_key_vault_access_policy.provisioner_key_vault_secrets) == 0 && length(azurerm_role_assignment.provisioner_key_vault_secrets) == 0
    error_message = "A vault holds one policy per principal."
  }
}

run "identity_that_is_also_the_deployer_is_refused" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-node"
    deployer_principal_id    = "AAAAAAAA-0000-0000-0000-00000000000A"
    deployer_principal_type  = "ServicePrincipal"
  }

  expect_failures = [data.azurerm_user_assigned_identity.cluster_node]
}

run "identity_that_is_also_an_operator_is_refused" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    provisioner_identity_id = "/subscriptions/99999999-0000-0000-0000-000000000000/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-provisioner"
    operator_principal_ids  = { me = "bbbbbbbb-0000-0000-0000-00000000000b" }
  }

  expect_failures = [data.azurerm_user_assigned_identity.provisioner]
}

run "a_name_instead_of_an_id_is_refused" {
  command = plan

  providers = {
    azurerm                      = azurerm.later
    azurerm.node_identity        = azurerm.node_identity
    azurerm.provisioner_identity = azurerm.provisioner_identity
  }

  variables {
    cluster_node_identity_id = "my-node"
    provisioner_identity_id  = "my-provisioner"
  }

  expect_failures = [var.cluster_node_identity_id, var.provisioner_identity_id]
}
