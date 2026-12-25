variable "admin_password_key_vault_id" {
  description = "OPTIONAL: Resource ID of the Key Vault holding the cluster admin password, needed only when admin_pwd_or_keyvault_secret_id is a secret URI (https://<vault>.vault.azure.net/secrets/...), which does not name the vault's resource group. The resource-ID form of the secret needs no help."
  type        = string
  default     = null

  validation {
    condition     = var.admin_password_key_vault_id != null || var.admin_pwd_or_keyvault_secret_id == null || !startswith(var.admin_pwd_or_keyvault_secret_id, "https://")
    error_message = "admin_pwd_or_keyvault_secret_id is a Key Vault secret URI, which does not carry the vault's resource group. Set admin_password_key_vault_id to that vault's resource ID so the deployer can be granted read access to the secret."
  }
}

variable "admin_pwd_or_keyvault_secret_id" {
  description = "OPTIONAL: The wrapper's admin_pwd_or_keyvault_secret_id. When it references a Key Vault secret, the deployer is granted read access to it (Key Vault Secrets User on the secret, or a Get access policy on a vault that uses access policies). A plaintext password grants nothing and is not used."
  type        = string
  default     = null
  sensitive   = true
}

variable "nexus_api_token_or_keyvault_secret_id" {
  description = "OPTIONAL: The wrapper's nexus_api_token_or_keyvault_secret_id. When it references a Key Vault secret, the deployer is granted read access to it (Key Vault Secrets User on the secret, or a Get access policy) and Reader on its vault. A plaintext token grants nothing and is not used."
  type        = string
  default     = null
  sensitive   = true
}

variable "nexus_key_vault_id" {
  description = "OPTIONAL: Resource ID of the Key Vault holding the Nexus API token, needed only when nexus_api_token_or_keyvault_secret_id is a secret URI, which does not name the vault's resource group."
  type        = string
  default     = null

  validation {
    condition     = var.nexus_key_vault_id != null || var.nexus_api_token_or_keyvault_secret_id == null || !startswith(coalesce(var.nexus_api_token_or_keyvault_secret_id, "-"), "https://")
    error_message = "nexus_api_token_or_keyvault_secret_id is a Key Vault secret URI, which does not carry the vault's resource group. Set nexus_key_vault_id to that vault's resource ID."
  }
}

variable "azure_subscription_id" {
  description = "Subscription the deployment lands in."
  type        = string
  nullable    = false
}

variable "location" {
  description = "Azure region for the resource group and managed identities."
  type        = string
  nullable    = false
}

variable "resource_group_name" {
  description = "The deployment's resource group -- the same value passed to the wrapper's resource_group_name. Created here unless create_resource_group is false."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-zA-Z0-9._()-]{1,90}$", var.resource_group_name)) && !endswith(var.resource_group_name, ".")
    error_message = "resource_group_name must be a valid Azure resource group name: 1-90 characters of letters, digits, periods, underscores, hyphens, or parentheses, not ending in a period."
  }
}

variable "create_resource_group" {
  description = "Create the resource group here (true) or reference one that already exists (false)."
  type        = bool
  default     = true
}

variable "subnet_id" {
  description = "Full resource ID of the cluster subnet -- the same value passed to the wrapper's subnet_id. Network join grants are scoped to its virtual network."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.subnet_id))
    error_message = "subnet_id must be a full subnet resource ID."
  }
}

variable "capacity_reservation_group_id" {
  description = "OPTIONAL: Inherited from the wrapper. When set, the deployer gets read and deploy/action on this capacity reservation group so the provider can place node VMs in it."
  type        = string
  default     = null

  validation {
    condition     = var.capacity_reservation_group_id == null || can(regex("(?i)^/subscriptions/[0-9a-f-]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/capacityReservationGroups/[^/]+$", var.capacity_reservation_group_id))
    error_message = "capacity_reservation_group_id must be a full capacity reservation group resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/capacityReservationGroups/<name>."
  }
}

variable "deployer_principal_id" {
  description = "OPTIONAL: Object ID of an existing principal to use as the deployer (a user, service principal, or the managed identity of a runner VM). When null, the default, this Terraform creates a user-assigned managed identity named <resource_group_name>-deployer instead -- attach it to the terraform runner VM (see the deployer_identity output)."
  type        = string
  default     = null
}

variable "deployer_principal_type" {
  description = "Principal type of deployer_principal_id: User, Group, or ServicePrincipal (managed identities are ServicePrincipal)."
  type        = string
  default     = "User"

  validation {
    condition     = contains(["User", "Group", "ServicePrincipal"], var.deployer_principal_type)
    error_message = "deployer_principal_type must be User, Group, or ServicePrincipal."
  }
}

variable "cluster_node_identity_id" {
  description = "OPTIONAL: The wrapper's cluster_node_identity_id, the resource ID of the user-assigned managed identity the cluster nodes run as. This module grants it the node roles, wherever it lives. Null, the default, creates <resource_group_name>-node instead."
  type        = string
  default     = null

  validation {
    condition     = can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.cluster_node_identity_id)) || try(length(var.cluster_node_identity_id), 0) == 0
    error_message = "cluster_node_identity_id must be a full resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>."
  }
}

variable "constrain_deployer_role_assignments" {
  description = "Put a condition on the Qumulo CNQ Deployer assignment so the deployer can create and delete only one kind of role assignment: App Configuration Data Reader for itself, the one the provider makes. Leave true. Set false only if something else the deployer runs needs other role assignments in the deployment resource group (for example qumulo_threat_detection_azure, which grants Key Vault Secrets User to its appliance identity); then extend the condition instead if you can, as PERMISSIONS.md describes."
  type        = bool
  default     = true
}

variable "deployer_caller_object_ids" {
  description = "OPTIONAL: Object IDs of the principals that actually run Terraform as the deployer, which the provider grants App Configuration Data Reader. Defaults to the deployer's own principal, which is right for the created identity, a service principal, or a user. Required when deployer_principal_type is Group: list the members (users or service principals) that run Terraform, since the provider assigns the role to the caller, not the group."
  type        = list(string)
  default     = null

  validation {
    condition     = var.deployer_caller_object_ids == null || alltrue([for id in coalesce(var.deployer_caller_object_ids, []) : can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", id))])
    error_message = "deployer_caller_object_ids must be object IDs (GUIDs)."
  }
}

variable "deletion_protection" {
  description = "Kept so the wrapper's terraform.tfvars, which sets it, still applies here. It no longer changes any grant: the lock write and delete actions are always granted, because the wrapper switches deletion_protection in place and that apply needs them."
  type        = bool
  default     = false
}

variable "ns_provision" {
  description = "The wrapper's ns_provision. When true, the deployer also gets the Qumulo CNQ Deployer role on the NeuralSearch appliance's resource group (see ns_resource_group_name and create_ns_resource_group)."
  type        = bool
  default     = false
  nullable    = false
}

variable "ns_resource_group_name" {
  description = "OPTIONAL: The wrapper's ns_resource_group_name, the NeuralSearch appliance's resource group. Null means the provider's default, <resource_group_name>-search. Used only when ns_provision is true."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.ns_resource_group_name == null || (can(regex("^[a-zA-Z0-9._()-]{1,90}$", var.ns_resource_group_name)) && !endswith(coalesce(var.ns_resource_group_name, "-"), "."))
    error_message = "ns_resource_group_name must be a valid Azure resource group name: 1-90 characters of letters, digits, periods, underscores, hyphens, or parentheses, not ending in a period."
  }

  validation {
    condition     = lower(coalesce(var.ns_resource_group_name, "-")) != lower(var.resource_group_name)
    error_message = "ns_resource_group_name must not be the cluster's resource_group_name: that group must stay dedicated to the cluster."
  }
}

variable "create_ns_resource_group" {
  description = "OPTIONAL: Create the NeuralSearch appliance's resource group here (true) or reference one that already exists (false). Null follows create_resource_group."
  type        = bool
  default     = null
  nullable    = true
}

variable "key_vault_id" {
  description = "OPTIONAL: Resource ID of a customer-managed Key Vault (the wrapper's key_vault_id). Key Vault grants are scoped to it instead of the deployment resource group."
  type        = string
  default     = null
}

variable "key_vault_key_id" {
  description = "OPTIONAL: The wrapper's key_vault_key_id, the key that encrypts the cluster's disks and storage accounts. When set, this module makes the cluster's disk encryption set and storage identity, gives both access to the key on its vault, and gives the deployer read access to the vault and the key. Do not change or remove it while the cluster exists; Terraform refuses a change that would delete what the cluster uses. Not used with adopted_encryption."
  type        = string
  default     = null

  validation {
    condition     = var.key_vault_key_id == null || can(regex("(?i)^/subscriptions/[0-9a-f-]+/resourceGroups/[^/]+/providers/Microsoft\\.KeyVault/vaults/[^/]+/keys/[^/]+$", var.key_vault_key_id))
    error_message = "key_vault_key_id must be a Key Vault key resource ID without a key version: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.KeyVault/vaults/<vault>/keys/<key>."
  }
}

variable "adopted_encryption" {
  description = "OPTIONAL: Set true only for a cluster adopted from azure-terraform-cnq that is encrypted with its own key. The provider manages that cluster's disk encryption set, so this module makes no set, identity, or grants for the key, and the deployer gets the rights to change and delete the set."
  type        = bool
  default     = false
  nullable    = false
}

variable "ssh_public_key_id" {
  description = "OPTIONAL: Resource ID of the Azure SSH key the wrapper's ssh_public_key_id will name. The deployer gets Reader on it, so the wrapper's plan can read the public key wherever the key lives."
  type        = string
  default     = null
  validation {
    condition     = var.ssh_public_key_id == null || can(regex("^/subscriptions/[0-9a-fA-F-]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/sshPublicKeys/[^/]+$", var.ssh_public_key_id))
    error_message = "ssh_public_key_id must be the resource ID of an Azure SSH key: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/sshPublicKeys/<name>."
  }
}

variable "custom_image_id" {
  description = "OPTIONAL: Custom VM image resource ID for cluster nodes (the wrapper's custom_image_id, which also supplies the provisioner's image -- there is no separate provisioner_custom_image_id). The deployer is granted Reader on the image (for a Compute Gallery image, on the whole gallery) so VMs can be created from it and from later images in the same gallery."
  type        = string
  default     = null
}

variable "persistent_storage_resource_group" {
  description = "OPTIONAL: Resource group holding persistent storage accounts when it differs from resource_group_name. Named to match the wrapper variable so the wrapper's terraform.tfvars supplies it directly. Must already exist. Deployer and node grants are extended to it."
  type        = string
  default     = null
}

variable "blob_private_dns_zone_id" {
  description = "OPTIONAL: Resource ID of the blob privatelink DNS zone the wrapper writes records into. Named to match the wrapper variable so the wrapper's terraform.tfvars supplies it directly. Grants the deployer Private DNS Zone Contributor on the zone."
  type        = string
  default     = null
}

variable "keyvault_private_dns_zone_id" {
  description = "OPTIONAL: Resource ID of the Key Vault privatelink DNS zone the wrapper writes records into. Named to match the wrapper variable so the wrapper's terraform.tfvars supplies it directly. Grants the deployer Private DNS Zone Contributor on the zone."
  type        = string
  default     = null
}

variable "appconfig_private_dns_zone_id" {
  description = "OPTIONAL: Resource ID of the App Configuration privatelink DNS zone the wrapper writes records into. Named to match the wrapper variable so the wrapper's terraform.tfvars supplies it directly. Grants the deployer Private DNS Zone Contributor on the zone."
  type        = string
  default     = null
}

variable "private_link_keyvault_dns_zone_id" {
  description = "OPTIONAL: Resource ID of the Key Vault privatelink DNS zone the provider registers the endpoint in. Named to match the wrapper variable so the wrapper's terraform.tfvars supplies it directly. Grants the deployer Private DNS Zone Contributor on the zone."
  type        = string
  default     = null
}

variable "private_link_appconfig_dns_zone_id" {
  description = "OPTIONAL: Resource ID of the App Configuration privatelink DNS zone the provider registers the endpoint in. Named to match the wrapper variable so the wrapper's terraform.tfvars supplies it directly. Grants the deployer Private DNS Zone Contributor on the zone."
  type        = string
  default     = null
}

variable "state_storage_account_id" {
  description = "OPTIONAL: Resource ID of the storage account holding Terraform state (backend \"azurerm\" with use_azuread_auth). Grants the deployer Storage Blob Data Contributor on it."
  type        = string
  default     = null
}

variable "operator_principal_ids" {
  description = "OPTIONAL: Object IDs of additional people who operate and troubleshoot deployments (not the deployment principal). Each gets read-only access at the deployment resource group: Reader, App Configuration Data Reader (the provisioner's status keys), Log Analytics Reader (the provisioner log), and the Qumulo CNQ Operator custom role (the VMs' boot-diagnostics serial logs, for tools/hooks/watch-hooks.sh). The identity running this Terraform is included automatically; see grant_executor_operator_access."
  type        = map(string)
  default     = {}
}

variable "grant_executor_operator_access" {
  description = "OPTIONAL: Give the identity running this Terraform the same read-only operator access as operator_principal_ids. Set false when this runs as a pipeline principal that should hold no standing grants."
  type        = bool
  default     = true
}

variable "include_soft_delete_purge" {
  description = "Include purge of soft-deleted Key Vaults and App Configuration stores in the subscription-scope grant. The provider purges these when recreating a deployment; omit to require manual purges instead."
  type        = bool
  default     = true
}

variable "role_definitions" {
  description = "OPTIONAL: Use existing custom role definitions instead of creating a set for this deployment. A map of role key => role definition GUID or resource ID, for example the role_definitions output of the role-definitions submodule. Keys: deployer, deployer_subscription, deployer_network, subnet_join, cluster_node, plus deployer_storage when persistent_storage_resource_group is set, deployer_capacity_reservation when capacity_reservation_group_id is set, deployer_encryption_key when key_vault_key_id is set, deployer_encryption (and not deployer_encryption_key) when adopted_encryption is true, and operator when there are operators (grant_executor_operator_access or operator_principal_ids). Each definition must be assignable at the scope it is used and grant at least this deployment's actions; the plan fails otherwise. Null, the default, creates the roles here as before."
  type        = map(string)
  default     = null

  validation {
    condition     = var.role_definitions == null || alltrue([for k, v in coalesce(var.role_definitions, {}) : contains(["deployer", "deployer_subscription", "deployer_network", "subnet_join", "cluster_node", "deployer_storage", "deployer_capacity_reservation", "deployer_encryption", "deployer_encryption_key", "operator"], k) && can(regex("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$", v))])
    error_message = "role_definitions keys must be role keys (deployer, deployer_subscription, deployer_network, subnet_join, cluster_node, deployer_storage, deployer_capacity_reservation, deployer_encryption, deployer_encryption_key, operator) and each value a role definition GUID or resource ID."
  }

  validation {
    condition = var.role_definitions == null || length(setsubtract(concat(
      ["deployer", "deployer_subscription", "deployer_network", "subnet_join", "cluster_node"],
      var.persistent_storage_resource_group == null ? [] : ["deployer_storage"],
      var.capacity_reservation_group_id == null ? [] : ["deployer_capacity_reservation"],
      var.adopted_encryption ? ["deployer_encryption"] : [],
      var.key_vault_key_id != null && !var.adopted_encryption ? ["deployer_encryption_key"] : [],
      var.grant_executor_operator_access || length(var.operator_principal_ids) > 0 ? ["operator"] : [],
    ), keys(coalesce(var.role_definitions, {})))) == 0
    error_message = "role_definitions must name every role this deployment assigns: deployer, deployer_subscription, deployer_network, subnet_join and cluster_node, plus deployer_storage when persistent_storage_resource_group is set, deployer_capacity_reservation when capacity_reservation_group_id is set, deployer_encryption_key when key_vault_key_id is set, deployer_encryption (and not deployer_encryption_key) when adopted_encryption is true, and operator when grant_executor_operator_access is true or operator_principal_ids is not empty."
  }
}

variable "provisioner_identity_id" {
  description = "OPTIONAL: The wrapper's provisioner_identity_id, the resource ID of the user-assigned managed identity the provisioner VM runs as. This module grants it the provisioner roles, wherever it lives. Null, the default, creates <resource_group_name>-provisioner instead."
  type        = string
  default     = null

  validation {
    condition     = can(regex("(?i)^/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.provisioner_identity_id)) || try(length(var.provisioner_identity_id), 0) == 0
    error_message = "provisioner_identity_id must be a full resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>."
  }
}

variable "name_suffix" {
  description = "OPTIONAL: Suffix making custom role names unique in the tenant when this module creates the roles. Defaults to resource_group_name. Unused with role_definitions."
  type        = string
  default     = null
}

variable "tags" {
  description = "OPTIONAL: Tags for the resource group and identities created here."
  type        = map(string)
  default     = {}
}
