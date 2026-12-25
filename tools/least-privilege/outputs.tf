output "resource_group_name" {
  description = "Pass to the wrapper's resource_group_name."
  value       = var.resource_group_name
}

output "cluster_node_identity_id" {
  description = "Pass to the wrapper's cluster_node_identity_id."
  value       = coalesce(var.cluster_node_identity_id, one(azurerm_user_assigned_identity.cluster_node[*].id))
}

output "provisioner_identity_id" {
  description = "Pass to the wrapper's provisioner_identity_id."
  value       = coalesce(var.provisioner_identity_id, one(azurerm_user_assigned_identity.provisioner[*].id))
}

output "disk_encryption_set_id" {
  description = "Pass to the wrapper's disk_encryption_set_id. Null unless this module made the set for key_vault_key_id."
  value       = local.create_encryption ? azapi_resource.disk_encryption_set[0].id : null
}

output "storage_encryption_identity_id" {
  description = "Pass to the wrapper's storage_encryption_identity_id. Null unless this module made the identity for key_vault_key_id."
  value       = local.create_encryption ? azurerm_user_assigned_identity.storage_encryption[0].id : null
}

output "deployer_identity" {
  description = "The created deployer identity (attach it to the terraform runner VM). Null when deployer_principal_id was supplied instead."
  value = var.deployer_principal_id == null ? {
    id           = azurerm_user_assigned_identity.deployer[0].id
    client_id    = azurerm_user_assigned_identity.deployer[0].client_id
    principal_id = azurerm_user_assigned_identity.deployer[0].principal_id
  } : null
}

output "deployer_role_definition_ids" {
  description = "The custom role definitions granted to the deployer principal, created here or supplied in role_definitions."
  value = {
    resource_group       = local.role_definition_ids.deployer
    subscription         = local.role_definition_ids.deployer_subscription
    network              = local.role_definition_ids.deployer_network
    persistent_storage   = var.persistent_storage_resource_group == null ? null : local.role_definition_ids.deployer_storage
    capacity_reservation = var.capacity_reservation_group_id == null ? null : local.role_definition_ids.deployer_capacity_reservation
    encryption           = var.adopted_encryption ? local.role_definition_ids.deployer_encryption : null
    encryption_key       = local.create_encryption ? local.role_definition_ids.deployer_encryption_key : null
  }
}

output "role_definition_ids" {
  description = "Every custom role this deployment uses, by role key (null for roles it does not need)."
  value       = local.role_definition_ids
}

output "wrapper_tfvars" {
  description = "Values to set in the wrapper's terraform.tfvars for this deployment."
  value = merge(
    {
      resource_group_name = var.resource_group_name
      subnet_id           = var.subnet_id
    },
    {
      cluster_node_identity_id = coalesce(var.cluster_node_identity_id, one(azurerm_user_assigned_identity.cluster_node[*].id))
      provisioner_identity_id  = coalesce(var.provisioner_identity_id, one(azurerm_user_assigned_identity.provisioner[*].id))
    },
    var.key_vault_id == null ? {} : { key_vault_id = var.key_vault_id },
    !local.create_encryption ? {} : {
      key_vault_key_id               = var.key_vault_key_id
      disk_encryption_set_id         = azapi_resource.disk_encryption_set[0].id
      storage_encryption_identity_id = azurerm_user_assigned_identity.storage_encryption[0].id
    },
    var.ssh_public_key_id == null ? {} : { ssh_public_key_id = var.ssh_public_key_id },
    var.ns_provision && var.ns_resource_group_name != null ? { ns_resource_group_name = var.ns_resource_group_name } : {},
  )
}

output "operator_role_definition_id" {
  description = "The Qumulo CNQ Operator custom role granted to each operator, created here or supplied in role_definitions. Null when there are no operators."
  value       = length(local.operator_ids) == 0 ? null : local.role_definition_ids.operator
}
