#Standalone least-privilege setup for CNQ Azure deployments. Run once as a privileged
#administrator; afterwards the deployment itself runs under the narrow grants created here.
#PERMISSIONS.md documents why every right below exists and walks through creating the same
#setup in the Azure Portal.

locals {
  suffix = coalesce(var.name_suffix, var.resource_group_name)

  subnet_id_parts = regex("^(?P<vnet_id>/subscriptions/(?P<subscription_id>[^/]+)/resourceGroups/(?P<resource_group>[^/]+)/providers/Microsoft.Network/virtualNetworks/[^/]+)/subnets/[^/]+$", var.subnet_id)
  vnet_id         = local.subnet_id_parts.vnet_id

  subscription_scope = "/subscriptions/${var.azure_subscription_id}"

  resource_group_id = var.create_resource_group ? azurerm_resource_group.deployment[0].id : data.azurerm_resource_group.deployment[0].id

  #The NeuralSearch appliance's group. The provider's default name is <resource_group_name>-search.
  search_resource_group_name   = coalesce(var.ns_resource_group_name, "${var.resource_group_name}-search")
  create_search_resource_group = coalesce(var.create_ns_resource_group, var.create_resource_group)
  search_resource_group_id     = !var.ns_provision ? null : (local.create_search_resource_group ? azurerm_resource_group.search[0].id : data.azurerm_resource_group.search[0].id)

  persistent_storage_scope = var.persistent_storage_resource_group == null ? null : data.azurerm_resource_group.persistent_storage[0].id

  key_vault_scope = coalesce(var.key_vault_id, local.resource_group_id)

  #A vault is granted by role assignments when it uses the RBAC permission model and by
  #access policies otherwise. The provider's own vault is always RBAC.
  key_vault_id_pattern = "^/subscriptions/[^/]+/resourceGroups/(?P<resource_group>[^/]+)/providers/Microsoft\\.KeyVault/vaults/(?P<name>[^/]+)$"

  customer_key_vault_parts = var.key_vault_id == null ? null : regex(local.key_vault_id_pattern, var.key_vault_id)
  customer_key_vault_rbac  = var.key_vault_id == null ? true : data.azurerm_key_vault.customer[0].rbac_authorization_enabled

  #The admin password reference is sensitive as a whole (it may be the password itself); only a
  #Key Vault secret resource ID is extracted from it, and that is not secret.
  admin_secret_id = nonsensitive(var.admin_pwd_or_keyvault_secret_id == null) ? null : nonsensitive(try(
    regex("^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.KeyVault/vaults/[^/]+/secrets/[^/]+$", var.admin_pwd_or_keyvault_secret_id),
    null,
  ))
  admin_password_vault_id    = var.admin_password_key_vault_id != null ? var.admin_password_key_vault_id : (local.admin_secret_id == null ? null : regex("^(.*)/secrets/[^/]+$", local.admin_secret_id)[0])
  admin_password_vault_parts = local.admin_password_vault_id == null ? null : regex(local.key_vault_id_pattern, local.admin_password_vault_id)
  admin_password_vault_rbac  = local.admin_password_vault_id == null ? true : data.azurerm_key_vault.admin_password[0].rbac_authorization_enabled
  #The read grant lands on the secret itself when the reference names it, else on the vault.
  admin_password_read_scope = local.admin_password_vault_id == null ? null : coalesce(local.admin_secret_id, local.admin_password_vault_id)

  #The Nexus API token reference works the same way (the provider requires a token since 1.4.39).
  nexus_secret_id = nonsensitive(var.nexus_api_token_or_keyvault_secret_id == null) ? null : nonsensitive(try(
    regex("^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.KeyVault/vaults/[^/]+/secrets/[^/]+$", var.nexus_api_token_or_keyvault_secret_id),
    null,
  ))
  nexus_vault_id    = var.nexus_key_vault_id != null ? var.nexus_key_vault_id : (local.nexus_secret_id == null ? null : regex("^(.*)/secrets/[^/]+$", local.nexus_secret_id)[0])
  nexus_vault_parts = local.nexus_vault_id == null ? null : regex(local.key_vault_id_pattern, local.nexus_vault_id)
  nexus_vault_rbac  = local.nexus_vault_id == null ? true : data.azurerm_key_vault.nexus[0].rbac_authorization_enabled
  nexus_read_scope  = local.nexus_vault_id == null ? null : coalesce(local.nexus_secret_id, local.nexus_vault_id)

  #The wrapper looks each referenced vault up (management plane) before reading the secret, so the
  #deployer needs Reader on the vault itself. The customer vault (key_vault_id) already has it.
  secret_vault_reader_scopes = toset([
    for v in distinct(compact([local.admin_password_vault_id, local.nexus_vault_id])) : v
    if var.key_vault_id == null || lower(v) != lower(coalesce(var.key_vault_id, "-"))
  ])

  #A gallery image is granted at its gallery, so a new image definition or version needs no new grant.
  #custom_image_id also supplies the provisioner's image (no separate provisioner_custom_image_id).
  image_scopes = toset([
    for id in compact([var.custom_image_id]) :
    can(regex("/galleries/[^/]+/images/", id)) ? regex("^(.*/galleries/[^/]+)/images/", id)[0] : id
  ])

  #The deployer defaults to a created identity; supplying deployer_principal_id overrides.
  create_deployer_identity = var.deployer_principal_id == null

  deployer_principal_id   = local.create_deployer_identity ? azurerm_user_assigned_identity.deployer[0].principal_id : var.deployer_principal_id
  deployer_principal_type = local.create_deployer_identity ? "ServicePrincipal" : var.deployer_principal_type

  operator_ids = toset(concat(
    var.grant_executor_operator_access ? [data.azurerm_client_config.current.object_id] : [],
    values(var.operator_principal_ids),
  ))

  #The identities the cluster runs as: the ones the wrapper's terraform.tfvars names, else
  #<resource_group_name>-node and -provisioner, created here. An ID that names one of those two is
  #this module's own identity pasted back from its output: it stays managed here, since dropping it
  #would delete an identity the cluster uses. Azure ignores the letter case of IDs, so they are
  #compared in lower case.
  identity_id_pattern = "(?i)^/subscriptions/(?P<subscription_id>[^/]+)/resourceGroups/(?P<resource_group>[^/]+)/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/(?P<name>[^/]+)$"
  identity_id_prefix  = "/subscriptions/${var.azure_subscription_id}/resourceGroups/${var.resource_group_name}/providers/Microsoft.ManagedIdentity/userAssignedIdentities/"
  own_node_id         = "${local.identity_id_prefix}${var.resource_group_name}-node"
  own_provisioner_id  = "${local.identity_id_prefix}${var.resource_group_name}-provisioner"

  node_identity_id        = coalesce(var.cluster_node_identity_id, local.own_node_id)
  provisioner_identity_id = coalesce(var.provisioner_identity_id, local.own_provisioner_id)
  used_identity_ids       = [lower(local.node_identity_id), lower(local.provisioner_identity_id)]
  one_identity            = local.used_identity_ids[0] == local.used_identity_ids[1]

  create_node_identity        = contains(local.used_identity_ids, lower(local.own_node_id))
  create_provisioner_identity = contains(local.used_identity_ids, lower(local.own_provisioner_id))

  #Any other ID is looked up, in its own subscription (versions.tf). Each role refers only to its own
  #resource: a node grant that also referred to the provisioner identity would be a dependency cycle
  #when that identity is removed.
  look_up_node_identity        = lower(local.node_identity_id) != lower(local.own_node_id)
  look_up_provisioner_identity = lower(local.provisioner_identity_id) != lower(local.own_provisioner_id)
  node_identity_parts          = regex(local.identity_id_pattern, local.node_identity_id)
  provisioner_identity_parts   = regex(local.identity_id_pattern, local.provisioner_identity_id)

  node_principal_id        = local.look_up_node_identity ? data.azurerm_user_assigned_identity.cluster_node[0].principal_id : azurerm_user_assigned_identity.cluster_node[0].principal_id
  provisioner_principal_id = local.look_up_provisioner_identity ? data.azurerm_user_assigned_identity.provisioner[0].principal_id : azurerm_user_assigned_identity.provisioner[0].principal_id

  #The Deployer role lets the deployer attach identities in the deployment resource group. One that
  #lives elsewhere needs its own grant.
  outside_identity_scopes = merge(
    local.look_up_node_identity && !startswith(lower(local.node_identity_id), lower(local.identity_id_prefix)) ? { cluster_node = data.azurerm_user_assigned_identity.cluster_node[0].id } : {},
    local.look_up_provisioner_identity && !local.one_identity && !startswith(lower(local.provisioner_identity_id), lower(local.identity_id_prefix)) ? { provisioner = data.azurerm_user_assigned_identity.provisioner[0].id } : {},
  )

  deployer_and_operator_ids = [for id in concat(compact([var.deployer_principal_id]), tolist(local.operator_ids)) : lower(id)]
}

data "azurerm_client_config" "current" {}

resource "azurerm_resource_group" "deployment" {
  count = var.create_resource_group ? 1 : 0

  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

data "azurerm_resource_group" "deployment" {
  count = var.create_resource_group ? 0 : 1

  name = var.resource_group_name
}

#Created here because the deployer's rights are per resource group: it cannot create the group itself.
#The provider uses a group that exists, and leaves it in place on destroy.
resource "azurerm_resource_group" "search" {
  count = var.ns_provision && local.create_search_resource_group ? 1 : 0

  name     = local.search_resource_group_name
  location = var.location
  tags     = var.tags
}

data "azurerm_resource_group" "search" {
  count = var.ns_provision && !local.create_search_resource_group ? 1 : 0

  name = local.search_resource_group_name

  lifecycle {
    postcondition {
      condition     = lower(replace(self.location, " ", "")) == lower(replace(var.location, " ", ""))
      error_message = "The NeuralSearch resource group must be in the cluster's region: the provider creates the appliance in the group's region, and it needs the cluster's virtual network."
    }
  }
}

data "azurerm_resource_group" "persistent_storage" {
  count = var.persistent_storage_resource_group == null ? 0 : 1

  name = var.persistent_storage_resource_group
}

#=======================================================================================
# Identities
#=======================================================================================

resource "azurerm_user_assigned_identity" "deployer" {
  count = local.create_deployer_identity ? 1 : 0

  name                = "${var.resource_group_name}-deployer"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags

  depends_on = [azurerm_resource_group.deployment]
}

resource "azurerm_user_assigned_identity" "cluster_node" {
  count = local.create_node_identity ? 1 : 0

  name                = "${var.resource_group_name}-node"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags

  depends_on = [azurerm_resource_group.deployment]
}

resource "azurerm_user_assigned_identity" "provisioner" {
  count = local.create_provisioner_identity ? 1 : 0

  name                = "${var.resource_group_name}-provisioner"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags

  depends_on = [azurerm_resource_group.deployment]
}

#Existing users keep their identities: these addresses gained a count, nothing is replaced.
moved {
  from = azurerm_user_assigned_identity.cluster_node
  to   = azurerm_user_assigned_identity.cluster_node[0]
}

moved {
  from = azurerm_user_assigned_identity.provisioner
  to   = azurerm_user_assigned_identity.provisioner[0]
}

data "azurerm_user_assigned_identity" "cluster_node" {
  count    = local.look_up_node_identity ? 1 : 0
  provider = azurerm.node_identity

  name                = local.node_identity_parts.name
  resource_group_name = local.node_identity_parts.resource_group

  lifecycle {
    postcondition {
      condition     = !contains(local.deployer_and_operator_ids, lower(self.principal_id))
      error_message = "cluster_node_identity_id names the principal that is also the deployer or an operator. Every node VM would hold those rights, and Azure refuses the same role twice. Use another principal for those (grant_executor_operator_access = false when this identity runs this module)."
    }
  }
}

data "azurerm_user_assigned_identity" "provisioner" {
  count    = local.look_up_provisioner_identity ? 1 : 0
  provider = azurerm.provisioner_identity

  name                = local.provisioner_identity_parts.name
  resource_group_name = local.provisioner_identity_parts.resource_group

  lifecycle {
    postcondition {
      condition     = !contains(local.deployer_and_operator_ids, lower(self.principal_id))
      error_message = "provisioner_identity_id names the principal that is also the deployer or an operator. The provisioner VM would hold those rights, and Azure refuses the same role twice. Use another principal for those (grant_executor_operator_access = false when this identity runs this module)."
    }
  }
}

#=======================================================================================
# Custom roles. By default this module creates its own set for the deployment, named with
# name_suffix. Set role_definitions to use an existing set instead -- for example one created once
# by the role-definitions submodule and shared by several deployments, or a versioned set staged for
# an upgrade. The permissions themselves live in modules/permissions, which both paths read.
#=======================================================================================

module "permissions" {
  source = "./modules/permissions"

  include_soft_delete_purge = var.include_soft_delete_purge
}

locals {
  create_role_definitions = var.role_definitions == null
  role_permissions        = module.permissions.roles

  #The roles this deployment assigns. Storage, capacity reservation, encryption, and operator only when used.
  required_role_keys = concat(
    ["deployer", "deployer_subscription", "deployer_network", "subnet_join", "cluster_node"],
    var.persistent_storage_resource_group == null ? [] : ["deployer_storage"],
    var.capacity_reservation_group_id == null ? [] : ["deployer_capacity_reservation"],
    var.adopted_encryption ? ["deployer_encryption"] : [],
    local.create_encryption ? ["deployer_encryption_key"] : [],
    length(local.operator_ids) == 0 ? [] : ["operator"],
  )

  #Supplied definitions may be given as a GUID or any role-definition resource ID; assignments use
  #the subscription-scoped form, which also resolves roles defined at a management group.
  supplied_role_guids = local.create_role_definitions ? {} : {
    for k, v in var.role_definitions : k => lower(regex("([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$", v)[0])
  }

  role_definition_ids = local.create_role_definitions ? {
    deployer                      = azurerm_role_definition.deployer[0].role_definition_resource_id
    deployer_subscription         = azurerm_role_definition.deployer_subscription[0].role_definition_resource_id
    deployer_network              = azurerm_role_definition.deployer_network[0].role_definition_resource_id
    subnet_join                   = azurerm_role_definition.subnet_join[0].role_definition_resource_id
    cluster_node                  = azurerm_role_definition.cluster_node[0].role_definition_resource_id
    deployer_storage              = try(azurerm_role_definition.deployer_storage[0].role_definition_resource_id, null)
    deployer_capacity_reservation = try(azurerm_role_definition.deployer_capacity_reservation[0].role_definition_resource_id, null)
    deployer_encryption           = try(azurerm_role_definition.deployer_encryption[0].role_definition_resource_id, null)
    deployer_encryption_key       = try(azurerm_role_definition.deployer_encryption_key[0].role_definition_resource_id, null)
    operator                      = try(azurerm_role_definition.operator[0].role_definition_resource_id, null)
    } : {
    for k in keys(module.permissions.roles) : k => (
      contains(keys(local.supplied_role_guids), k)
      ? "/subscriptions/${var.azure_subscription_id}/providers/Microsoft.Authorization/roleDefinitions/${local.supplied_role_guids[k]}"
      : null
    )
  }
}

#Existing users keep their roles: these addresses gained a count, nothing is replaced.
moved {
  from = azurerm_role_definition.deployer
  to   = azurerm_role_definition.deployer[0]
}

moved {
  from = azurerm_role_definition.deployer_subscription
  to   = azurerm_role_definition.deployer_subscription[0]
}

moved {
  from = azurerm_role_definition.deployer_network
  to   = azurerm_role_definition.deployer_network[0]
}

moved {
  from = azurerm_role_definition.subnet_join
  to   = azurerm_role_definition.subnet_join[0]
}

moved {
  from = azurerm_role_definition.cluster_node
  to   = azurerm_role_definition.cluster_node[0]
}

#Each supplied definition must grant at least what this deployment's settings need (
#include_soft_delete_purge change the lists). Wildcards and NotActions are honoured; extra rights
#are the owner's choice and are allowed.
data "azurerm_role_definition" "supplied" {
  for_each = local.create_role_definitions ? {} : { for k in local.required_role_keys : k => local.supplied_role_guids[k] if contains(keys(local.supplied_role_guids), k) }

  role_definition_id = each.value
  scope              = local.subscription_scope

  lifecycle {
    postcondition {
      condition = alltrue(concat(
        [for a in local.role_permissions[each.key].actions :
          anytrue([for p in flatten(self.permissions[*].actions) : can(regex("(?i)^${replace(replace(p, ".", "\\."), "*", ".*")}$", a))]) &&
          !anytrue([for p in flatten(self.permissions[*].not_actions) : can(regex("(?i)^${replace(replace(p, ".", "\\."), "*", ".*")}$", a))])
        ],
        [for a in local.role_permissions[each.key].data_actions :
          anytrue([for p in flatten(self.permissions[*].data_actions) : can(regex("(?i)^${replace(replace(p, ".", "\\."), "*", ".*")}$", a))]) &&
          !anytrue([for p in flatten(self.permissions[*].not_data_actions) : can(regex("(?i)^${replace(replace(p, ".", "\\."), "*", ".*")}$", a))])
        ],
      ))
      error_message = "The role definition supplied for ${each.key} (${self.name}) lacks actions this deployment needs. Re-create it with the role-definitions submodule using the same include_soft_delete_purge setting, or see PERMISSIONS.md."
    }
  }
}

#=======================================================================================
# Custom role: deployer, resource-group scope
#=======================================================================================

resource "azurerm_role_definition" "deployer" {
  count = local.create_role_definitions ? 1 : 0

  name        = "${local.role_permissions.deployer.name} (${local.suffix})"
  scope       = local.resource_group_id
  description = local.role_permissions.deployer.description

  assignable_scopes = compact([local.resource_group_id, local.search_resource_group_id])

  permissions {
    actions      = local.role_permissions.deployer.actions
    data_actions = local.role_permissions.deployer.data_actions
  }
}

#=======================================================================================
# Custom role: deployer, subscription scope
#=======================================================================================

resource "azurerm_role_definition" "deployer_subscription" {
  count = local.create_role_definitions ? 1 : 0

  name        = "${local.role_permissions.deployer_subscription.name} (${local.suffix})"
  scope       = local.subscription_scope
  description = local.role_permissions.deployer_subscription.description

  assignable_scopes = [local.subscription_scope]

  permissions {
    actions      = local.role_permissions.deployer_subscription.actions
    data_actions = local.role_permissions.deployer_subscription.data_actions
  }
}

#=======================================================================================
# Custom roles: network, virtual-network scope
#=======================================================================================

resource "azurerm_role_definition" "deployer_network" {
  count = local.create_role_definitions ? 1 : 0

  name        = "${local.role_permissions.deployer_network.name} (${local.suffix})"
  scope       = local.vnet_id
  description = local.role_permissions.deployer_network.description

  assignable_scopes = [local.vnet_id]

  permissions {
    actions      = local.role_permissions.deployer_network.actions
    data_actions = local.role_permissions.deployer_network.data_actions
  }
}

resource "azurerm_role_definition" "subnet_join" {
  count = local.create_role_definitions ? 1 : 0

  name        = "${local.role_permissions.subnet_join.name} (${local.suffix})"
  scope       = local.vnet_id
  description = local.role_permissions.subnet_join.description

  assignable_scopes = [local.vnet_id]

  permissions {
    actions      = local.role_permissions.subnet_join.actions
    data_actions = local.role_permissions.subnet_join.data_actions
  }
}

#=======================================================================================
# Custom role: deployer storage, persistent-storage resource-group scope
#=======================================================================================

resource "azurerm_role_definition" "deployer_storage" {
  count = local.create_role_definitions && var.persistent_storage_resource_group != null ? 1 : 0

  name        = "${local.role_permissions.deployer_storage.name} (${local.suffix})"
  scope       = local.persistent_storage_scope
  description = local.role_permissions.deployer_storage.description

  assignable_scopes = [local.persistent_storage_scope]

  permissions {
    actions      = local.role_permissions.deployer_storage.actions
    data_actions = local.role_permissions.deployer_storage.data_actions
  }
}

#=======================================================================================
# Custom role: cluster node, resource-group scope
#=======================================================================================

resource "azurerm_role_definition" "cluster_node" {
  count = local.create_role_definitions ? 1 : 0

  name        = "${local.role_permissions.cluster_node.name} (${local.suffix})"
  scope       = local.resource_group_id
  description = local.role_permissions.cluster_node.description

  assignable_scopes = [local.resource_group_id]

  permissions {
    actions      = local.role_permissions.cluster_node.actions
    data_actions = local.role_permissions.cluster_node.data_actions
  }
}

#=======================================================================================
# Custom role: operator, resource-group scope
#=======================================================================================

resource "azurerm_role_definition" "operator" {
  count = local.create_role_definitions && length(local.operator_ids) > 0 ? 1 : 0

  name        = "${local.role_permissions.operator.name} (${local.suffix})"
  scope       = local.resource_group_id
  description = local.role_permissions.operator.description

  assignable_scopes = [local.resource_group_id]

  permissions {
    actions      = local.role_permissions.operator.actions
    data_actions = local.role_permissions.operator.data_actions
  }
}

#=======================================================================================
# Deployer role assignments
#=======================================================================================

#The Deployer role carries roleAssignments/write and /delete at the deployment resource group, because
#the provider grants the principal running Terraform App Configuration Data Reader on the cluster's
#App Configuration store. Without a condition, a holder of a deployer token could assign itself Owner
#on the group (and, for the created identity, add a federated credential to it). The condition limits
#role-assignment writes and deletes to that one built-in role for the deployer's own principal(s).
locals {
  app_configuration_data_reader_role_id = "516239f1-63e1-4d78-a4de-a74fb236a071"

  deployer_caller_object_ids = var.deployer_caller_object_ids != null ? var.deployer_caller_object_ids : [local.deployer_principal_id]

  deployer_role_assignment_condition = <<-EOT
    (
     (
      !(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})
     )
     OR
     (
      @Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${local.app_configuration_data_reader_role_id}}
      AND
      @Request[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAnyValues:GuidEquals {${join(", ", local.deployer_caller_object_ids)}}
     )
    )
    AND
    (
     (
      !(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})
     )
     OR
     (
      @Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {${local.app_configuration_data_reader_role_id}}
      AND
      @Resource[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAnyValues:GuidEquals {${join(", ", local.deployer_caller_object_ids)}}
     )
    )
  EOT
}

resource "azurerm_role_assignment" "deployer_resource_group" {
  scope                            = local.resource_group_id
  role_definition_id               = local.role_definition_ids.deployer
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  condition         = var.constrain_deployer_role_assignments ? local.deployer_role_assignment_condition : null
  condition_version = var.constrain_deployer_role_assignments ? "2.0" : null

  #Moving to another role definition set (role_definitions) replaces this assignment. Create the new
  #one first: deleting a principal's assignment and recreating it at the same scope left the deployer
  #without working rights for about 25 minutes in testing, though the new assignment existed at once.
  #A condition change keeps the same role and scope, which Azure refuses as a duplicate
  #(RoleAssignmentExists) before anything is deleted. That is deliberate: the CHANGELOG gives the
  #targeted destroy that takes the outage at a time the operator chooses.
  lifecycle {
    create_before_destroy = true

    precondition {
      condition     = !var.constrain_deployer_role_assignments || local.deployer_principal_type != "Group" || var.deployer_caller_object_ids != null
      error_message = "With a Group as the deployer, set deployer_caller_object_ids to the members that run Terraform: the provider grants App Configuration Data Reader to the caller, and the condition must name it."
    }
  }
}

#The same role, under the same condition, on the NeuralSearch appliance's resource group.
resource "azurerm_role_assignment" "deployer_search" {
  count = var.ns_provision ? 1 : 0

  scope                            = local.search_resource_group_id
  role_definition_id               = local.role_definition_ids.deployer
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  condition         = var.constrain_deployer_role_assignments ? local.deployer_role_assignment_condition : null
  condition_version = var.constrain_deployer_role_assignments ? "2.0" : null

  lifecycle {
    create_before_destroy = true
  }
}

resource "azurerm_role_assignment" "deployer_persistent_storage" {
  count = var.persistent_storage_resource_group == null ? 0 : 1

  scope                            = local.persistent_storage_scope
  role_definition_id               = local.role_definition_ids.deployer_storage
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  #Create the replacement first; see deployer_resource_group.
  lifecycle {
    create_before_destroy = true
  }
}

resource "azurerm_role_assignment" "deployer_subscription" {
  scope                            = local.subscription_scope
  role_definition_id               = local.role_definition_ids.deployer_subscription
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  #Create the replacement first; see deployer_resource_group.
  lifecycle {
    create_before_destroy = true
  }
}

resource "azurerm_role_assignment" "deployer_network" {
  scope                            = local.vnet_id
  role_definition_id               = local.role_definition_ids.deployer_network
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  #Create the replacement first; see deployer_resource_group.
  lifecycle {
    create_before_destroy = true
  }
}

data "azurerm_key_vault" "customer" {
  count = var.key_vault_id == null ? 0 : 1

  name                = local.customer_key_vault_parts.name
  resource_group_name = local.customer_key_vault_parts.resource_group
}

resource "azurerm_role_assignment" "deployer_customer_key_vault" {
  count = var.key_vault_id != null && local.customer_key_vault_rbac ? 1 : 0

  scope                            = var.key_vault_id
  role_definition_name             = "Key Vault Administrator"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  #For ignore_changes see node_key_vault_secrets.
  lifecycle {
    ignore_changes = [description, skip_service_principal_aad_check]
  }
}

#Access-policy vault: the management-plane read the provider needs comes from Reader, the
#data plane from the policy below.
resource "azurerm_role_assignment" "deployer_customer_key_vault_reader" {
  count = var.key_vault_id != null && !local.customer_key_vault_rbac ? 1 : 0

  scope                            = var.key_vault_id
  role_definition_name             = "Reader"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity
}

#The wrapper reads the SSH key at plan time, which fails before anything is created
#when the deployer cannot see it. Reader on the key resource itself covers a key kept
#outside the deployment's resource groups.
resource "azurerm_role_assignment" "deployer_ssh_public_key" {
  count = var.ssh_public_key_id == null ? 0 : 1

  scope                            = var.ssh_public_key_id
  role_definition_name             = "Reader"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity
}

resource "azurerm_key_vault_access_policy" "deployer_customer_key_vault" {
  count = var.key_vault_id != null && !local.customer_key_vault_rbac ? 1 : 0

  key_vault_id = var.key_vault_id
  tenant_id    = data.azurerm_client_config.current.tenant_id
  object_id    = local.deployer_principal_id

  secret_permissions  = ["Get", "List", "Set", "Delete", "Recover"]
  storage_permissions = ["Get", "List", "Set", "Delete", "GetSAS", "ListSAS", "SetSAS", "DeleteSAS"]
}

#The provider associates every node VM it creates with the capacity reservation group, which
#Azure authorizes as deploy/action on the group. A custom role's assignable scope cannot be a
#single resource, so the role is defined on the group's resource group and assigned on the group.
locals {
  capacity_reservation_group_rg_id = var.capacity_reservation_group_id == null ? null : regex("(?i)^(/subscriptions/[^/]+/resourceGroups/[^/]+)/", var.capacity_reservation_group_id)[0]
}

resource "azurerm_role_definition" "deployer_capacity_reservation" {
  count = local.create_role_definitions && var.capacity_reservation_group_id != null ? 1 : 0

  name        = "${local.role_permissions.deployer_capacity_reservation.name} (${local.suffix})"
  scope       = local.capacity_reservation_group_rg_id
  description = local.role_permissions.deployer_capacity_reservation.description

  assignable_scopes = [local.capacity_reservation_group_rg_id]

  permissions {
    actions      = local.role_permissions.deployer_capacity_reservation.actions
    data_actions = local.role_permissions.deployer_capacity_reservation.data_actions
  }
}

resource "azurerm_role_assignment" "deployer_capacity_reservation" {
  count = var.capacity_reservation_group_id == null ? 0 : 1

  scope                            = var.capacity_reservation_group_id
  role_definition_id               = local.role_definition_ids.deployer_capacity_reservation
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  #Create the replacement first; see deployer_resource_group.
  lifecycle {
    create_before_destroy = true
  }
}

#=======================================================================================
# Customer-managed encryption key (key_vault_key_id)
#=======================================================================================

#The cluster gets a finished disk encryption set and storage identity, so the deployer never needs
#role-assignment rights on the key's vault. The provider manages the set of an adopted cluster.
locals {
  create_encryption = var.key_vault_key_id != null && !var.adopted_encryption

  #Rebuilt in one letter case: correcting the case of key_vault_key_id must not replace any
  #assignment on the vault, which would cut a running cluster off from its key. Azure returns a scope
  #in the letter case it was created with.
  encryption_key_parts   = var.key_vault_key_id == null ? null : regex("(?i)^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft\\.KeyVault/vaults/([^/]+)/keys/([^/]+)$", var.key_vault_key_id)
  encryption_vault_rg_id = var.key_vault_key_id == null ? null : "/subscriptions/${lower(local.encryption_key_parts[0])}/resourceGroups/${lower(local.encryption_key_parts[1])}"
  encryption_vault_id    = var.key_vault_key_id == null ? null : "${local.encryption_vault_rg_id}/providers/Microsoft.KeyVault/vaults/${lower(local.encryption_key_parts[2])}"

  #Azure allows 80 letters, digits, underscores, and hyphens here, fewer than in a resource group name.
  disk_encryption_set_name = "${substr(replace(var.resource_group_name, "/[^A-Za-z0-9_-]/", "-"), 0, 64)}-disk-encryption"
}

resource "azurerm_user_assigned_identity" "storage_encryption" {
  count = local.create_encryption ? 1 : 0

  name                = "${var.resource_group_name}-storage-encryption"
  location            = var.location
  resource_group_name = var.resource_group_name
  tags                = var.tags

  depends_on = [azurerm_resource_group.deployment]

  #A cluster that loses this identity, the set, or their access to the key loses access to its data.
  #So Terraform refuses every plan that deletes or replaces one of them, whatever caused it. Once the
  #cluster is destroyed, allow_encryption_destroy.tf.example lifts this; see the README.
  lifecycle {
    prevent_destroy = true
  }
}

#azapi, because azurerm_disk_encryption_set and azurerm_key_vault_key read the key from the vault
#itself, and the vault's firewall may refuse the machine that runs this.
data "azapi_resource" "encryption_key" {
  count = local.create_encryption ? 1 : 0

  type                   = "Microsoft.KeyVault/vaults/keys@2023-07-01"
  resource_id            = "${local.encryption_vault_id}/keys/${local.encryption_key_parts[3]}"
  response_export_values = { versioned_url = "properties.keyUriWithVersion" }
}

resource "azapi_resource" "disk_encryption_set" {
  count = local.create_encryption ? 1 : 0

  type      = "Microsoft.Compute/diskEncryptionSets@2023-10-02"
  name      = local.disk_encryption_set_name
  parent_id = local.resource_group_id
  location  = var.location
  tags      = var.tags

  identity {
    type = "SystemAssigned"
  }

  body = {
    properties = {
      encryptionType                    = "EncryptionAtRestWithCustomerKey"
      rotationToLatestKeyVersionEnabled = true
      #Azure requires a version here, even though it moves the set to each new one.
      activeKey = { keyUrl = data.azapi_resource.encryption_key[0].output.versioned_url }
    }
  }

  #A running cluster needs this; see storage_encryption.
  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_role_assignment" "storage_encryption_key" {
  count = local.create_encryption ? 1 : 0

  scope                            = local.encryption_vault_id
  role_definition_name             = "Key Vault Crypto Service Encryption User"
  principal_id                     = azurerm_user_assigned_identity.storage_encryption[0].principal_id
  skip_service_principal_aad_check = true

  #A running cluster needs this; see storage_encryption.
  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_role_assignment" "disk_encryption_set_key" {
  for_each = local.create_encryption ? toset(["Key Vault Crypto Service Encryption User", "Reader"]) : toset([])

  scope                            = local.encryption_vault_id
  role_definition_name             = each.value
  principal_id                     = azapi_resource.disk_encryption_set[0].identity[0].principal_id
  skip_service_principal_aad_check = true

  #A running cluster needs this; see storage_encryption.
  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_role_definition" "deployer_encryption" {
  count = local.create_role_definitions && var.adopted_encryption ? 1 : 0

  name        = "${local.role_permissions.deployer_encryption.name} (${local.suffix})"
  scope       = local.resource_group_id
  description = local.role_permissions.deployer_encryption.description

  assignable_scopes = [local.resource_group_id]

  permissions {
    actions      = local.role_permissions.deployer_encryption.actions
    data_actions = local.role_permissions.deployer_encryption.data_actions
  }
}

#Defined on the vault's resource group and assigned on the vault; see deployer_capacity_reservation.
resource "azurerm_role_definition" "deployer_encryption_key" {
  count = local.create_role_definitions && local.create_encryption ? 1 : 0

  name        = "${local.role_permissions.deployer_encryption_key.name} (${local.suffix})"
  scope       = local.encryption_vault_rg_id
  description = local.role_permissions.deployer_encryption_key.description

  assignable_scopes = [local.encryption_vault_rg_id]

  permissions {
    actions      = local.role_permissions.deployer_encryption_key.actions
    data_actions = local.role_permissions.deployer_encryption_key.data_actions
  }
}

resource "azurerm_role_assignment" "deployer_encryption" {
  count = var.adopted_encryption ? 1 : 0

  scope                            = local.resource_group_id
  role_definition_id               = local.role_definition_ids.deployer_encryption
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  #Create the replacement first; see deployer_resource_group.
  lifecycle {
    create_before_destroy = true
  }
}

resource "azurerm_role_assignment" "deployer_encryption_key" {
  count = local.create_encryption ? 1 : 0

  scope                            = local.encryption_vault_id
  role_definition_id               = local.role_definition_ids.deployer_encryption_key
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  #Create the replacement first; see deployer_resource_group.
  lifecycle {
    create_before_destroy = true
  }
}

data "azurerm_key_vault" "admin_password" {
  count = local.admin_password_vault_id == null ? 0 : 1

  name                = local.admin_password_vault_parts.name
  resource_group_name = local.admin_password_vault_parts.resource_group
}

resource "azurerm_role_assignment" "deployer_admin_password_secret" {
  count = local.admin_password_vault_id != null && local.admin_password_vault_rbac ? 1 : 0

  scope                            = local.admin_password_read_scope
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity
}

resource "azurerm_key_vault_access_policy" "deployer_admin_password_secret" {
  count = local.admin_password_vault_id != null && !local.admin_password_vault_rbac ? 1 : 0

  key_vault_id = local.admin_password_vault_id
  tenant_id    = data.azurerm_client_config.current.tenant_id
  object_id    = local.deployer_principal_id

  secret_permissions = ["Get"]
}

data "azurerm_key_vault" "nexus" {
  count = local.nexus_vault_id == null ? 0 : 1

  name                = local.nexus_vault_parts.name
  resource_group_name = local.nexus_vault_parts.resource_group
}

resource "azurerm_role_assignment" "deployer_nexus_secret" {
  count = local.nexus_vault_id != null && local.nexus_vault_rbac && local.nexus_read_scope != local.admin_password_read_scope ? 1 : 0

  scope                            = local.nexus_read_scope
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity
}

#One access policy per principal and vault: when both secrets share a vault, the admin-password
#policy already grants Get.
resource "azurerm_key_vault_access_policy" "deployer_nexus_secret" {
  count = local.nexus_vault_id != null && !local.nexus_vault_rbac && lower(coalesce(local.nexus_vault_id, "-")) != lower(coalesce(local.admin_password_vault_id, "-")) ? 1 : 0

  key_vault_id = local.nexus_vault_id
  tenant_id    = data.azurerm_client_config.current.tenant_id
  object_id    = local.deployer_principal_id

  secret_permissions = ["Get"]
}

resource "azurerm_role_assignment" "deployer_secret_vault_reader" {
  for_each = local.secret_vault_reader_scopes

  scope                            = each.value
  role_definition_name             = "Reader"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity
}

resource "azurerm_role_assignment" "deployer_image_reader" {
  for_each = local.image_scopes

  scope                            = each.value
  role_definition_name             = "Reader"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity
}

resource "azurerm_role_assignment" "deployer_private_dns" {
  for_each = toset(compact([
    var.blob_private_dns_zone_id,
    var.keyvault_private_dns_zone_id,
    var.appconfig_private_dns_zone_id,
    var.private_link_keyvault_dns_zone_id,
    var.private_link_appconfig_dns_zone_id,
  ]))

  scope                            = each.value
  role_definition_name             = "Private DNS Zone Contributor"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity
}

#Attach a cluster identity that lives outside the deployment resource group to the VMs, and read it.
resource "azurerm_role_assignment" "deployer_cluster_identity" {
  for_each = local.outside_identity_scopes

  scope                            = each.value
  role_definition_name             = "Managed Identity Operator"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity

  #For ignore_changes see node_key_vault_secrets.
  lifecycle {
    ignore_changes = [description, skip_service_principal_aad_check]
  }
}

resource "azurerm_role_assignment" "deployer_state_storage" {
  count = var.state_storage_account_id == null ? 0 : 1

  scope                            = var.state_storage_account_id
  role_definition_name             = "Storage Blob Data Contributor"
  principal_id                     = local.deployer_principal_id
  principal_type                   = local.deployer_principal_type
  skip_service_principal_aad_check = local.create_deployer_identity
}

#=======================================================================================
# Operator (human) read-only assignments
#=======================================================================================

resource "azurerm_role_assignment" "operator_reader" {
  for_each = local.operator_ids

  scope                = local.resource_group_id
  role_definition_name = "Reader"
  principal_id         = each.value
}

resource "azurerm_role_assignment" "operator_appconfig_data_reader" {
  for_each = local.operator_ids

  scope                = local.resource_group_id
  role_definition_name = "App Configuration Data Reader"
  principal_id         = each.value
}

resource "azurerm_role_assignment" "operator_log_reader" {
  for_each = local.operator_ids

  scope                = local.resource_group_id
  role_definition_name = "Log Analytics Reader"
  principal_id         = each.value
}

#Reader does not include the boot-diagnostics read that tools/hooks/watch-hooks.sh/.ps1 make.
resource "azurerm_role_assignment" "operator_boot_diagnostics" {
  for_each = local.operator_ids

  scope              = local.resource_group_id
  role_definition_id = local.role_definition_ids.operator
  principal_id       = each.value

  #Create the replacement first; see deployer_resource_group.
  lifecycle {
    create_before_destroy = true
  }
}

#=======================================================================================
# Cluster node identity role assignments
#=======================================================================================

resource "azurerm_role_assignment" "node_nics" {
  scope                            = local.resource_group_id
  role_definition_id               = local.role_definition_ids.cluster_node
  principal_id                     = local.node_principal_id
  skip_service_principal_aad_check = true

  #Running clusters use this role (floating IPs). Moving to another role definition set replaces
  #the assignment; create the new one first so the node identity never goes without it.
  #For ignore_changes see node_key_vault_secrets.
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [description, skip_service_principal_aad_check]
  }
}

resource "azurerm_role_assignment" "node_subnet_join" {
  scope                            = local.vnet_id
  role_definition_id               = local.role_definition_ids.subnet_join
  principal_id                     = local.node_principal_id
  skip_service_principal_aad_check = true

  #Running clusters use this role (floating IPs). Moving to another role definition set replaces
  #the assignment; create the new one first so the node identity never goes without it.
  #For ignore_changes see node_key_vault_secrets.
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [description, skip_service_principal_aad_check]
  }
}

resource "azurerm_role_assignment" "node_key_vault_secrets" {
  count = local.customer_key_vault_rbac ? 1 : 0

  scope                            = local.key_vault_scope
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = local.node_principal_id
  skip_service_principal_aad_check = true

  #An identity of your own may already hold a built-in role here, and is then imported (README.md).
  #The two attributes exist only in that import or in this configuration; a difference must not plan
  #a change, which azurerm refuses. A replacement creates first, so Azure refuses it as a duplicate
  #before the running cluster loses the role.
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [description, skip_service_principal_aad_check]
  }
}

moved {
  from = azurerm_role_assignment.node_key_vault_secrets
  to   = azurerm_role_assignment.node_key_vault_secrets[0]
}

moved {
  from = azurerm_role_assignment.provisioner_key_vault_secrets
  to   = azurerm_role_assignment.provisioner_key_vault_secrets[0]
}

resource "azurerm_key_vault_access_policy" "node_key_vault_secrets" {
  count = local.customer_key_vault_rbac ? 0 : 1

  key_vault_id = var.key_vault_id
  tenant_id    = data.azurerm_client_config.current.tenant_id
  object_id    = local.node_principal_id

  secret_permissions = ["Get", "List"]
}

resource "azurerm_role_assignment" "node_blob_reader" {
  scope                            = coalesce(local.persistent_storage_scope, local.resource_group_id)
  role_definition_name             = "Storage Blob Data Reader"
  principal_id                     = local.node_principal_id
  skip_service_principal_aad_check = true

  #See node_key_vault_secrets.
  lifecycle {
    create_before_destroy = true
    ignore_changes        = [description, skip_service_principal_aad_check]
  }
}

#=======================================================================================
# Provisioner identity role assignments
#=======================================================================================

resource "azurerm_role_assignment" "provisioner_appconfig_data_owner" {
  scope                            = local.resource_group_id
  role_definition_name             = "App Configuration Data Owner"
  principal_id                     = local.provisioner_principal_id
  skip_service_principal_aad_check = true

  #See node_key_vault_secrets. No create_before_destroy: with it, moving from <rg>-provisioner to
  #another identity is a dependency cycle for states written before the identities had a count.
  lifecycle {
    ignore_changes = [description, skip_service_principal_aad_check]
  }
}

resource "azurerm_role_assignment" "provisioner_reader" {
  scope                            = local.resource_group_id
  role_definition_name             = "Reader"
  principal_id                     = local.provisioner_principal_id
  skip_service_principal_aad_check = true

  #See node_key_vault_secrets.
  lifecycle {
    ignore_changes = [description, skip_service_principal_aad_check]
  }
}

#One identity in both roles already has this grant as the node identity.
resource "azurerm_role_assignment" "provisioner_key_vault_secrets" {
  count = local.customer_key_vault_rbac && !local.one_identity ? 1 : 0

  scope                            = local.key_vault_scope
  role_definition_name             = "Key Vault Secrets User"
  principal_id                     = local.provisioner_principal_id
  skip_service_principal_aad_check = true

  #See node_key_vault_secrets.
  lifecycle {
    ignore_changes = [description, skip_service_principal_aad_check]
  }
}

resource "azurerm_key_vault_access_policy" "provisioner_key_vault_secrets" {
  count = local.customer_key_vault_rbac || local.one_identity ? 0 : 1

  key_vault_id = var.key_vault_id
  tenant_id    = data.azurerm_client_config.current.tenant_id
  object_id    = local.provisioner_principal_id

  secret_permissions = ["Get", "List"]
}
