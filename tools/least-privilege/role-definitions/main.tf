#Creates one set of Qumulo CNQ custom roles to share across deployments, or to stage as a new
#version before an upgrade. Pass its role_definitions output to the least-privilege module's
#role_definitions input; that module then creates only identities and role assignments.
#
#Role definition IDs are derived from the subscription, role and name_suffix, so they are known
#before apply and stay the same if the set is re-created -- useful for an Azure condition that
#lets a team assign only these roles.
#
#To change permissions for running deployments, either re-apply this set (every deployment using it
#gets the change at once) or create a new set with a new name_suffix, point deployments at it one by
#one, and delete the old set when nothing uses it. Azure refuses to delete a role that is assigned.

module "permissions" {
  source = "../modules/permissions"

  include_soft_delete_purge = var.include_soft_delete_purge
}

locals {
  subscription_scope = "/subscriptions/${var.azure_subscription_id}"
  assignable_scopes  = coalesce(var.assignable_scopes, [local.subscription_scope])
  roles              = { for k, v in module.permissions.roles : k => v if contains(var.roles, k) }
}

resource "azurerm_role_definition" "this" {
  for_each = local.roles

  role_definition_id = uuidv5("url", "https://qumulo.com/cnq/least-privilege/${lower(var.azure_subscription_id)}/${each.key}/${var.name_suffix}")
  name               = "${each.value.name} (${var.name_suffix})"
  scope              = local.subscription_scope
  description        = each.value.description

  assignable_scopes = local.assignable_scopes

  permissions {
    actions      = each.value.actions
    data_actions = each.value.data_actions
  }
}
