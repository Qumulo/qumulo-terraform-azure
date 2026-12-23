variable "azure_subscription_id" {
  description = "Subscription the role definitions are created in."
  type        = string
  nullable    = false
}

variable "name_suffix" {
  description = "Suffix for the role names, unique in the tenant, for example \"shared\" or a version such as \"v2\". Each set of roles needs its own suffix. Changing it on an existing set renames the roles in place."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[A-Za-z0-9._ -]{1,40}$", var.name_suffix))
    error_message = "name_suffix must be 1-40 letters, digits, spaces, periods, underscores or hyphens."
  }
}

variable "assignable_scopes" {
  description = "OPTIONAL: Where the roles may be assigned: subscription or resource group IDs. Defaults to the subscription. Every deployment that uses this set must sit inside one of them, including its virtual network, persistent-storage group, capacity reservation group, and encryption key vault. Management groups are not supported: the Deployer roles carry data actions, which Azure does not allow in roles assignable at a management group."
  type        = list(string)
  default     = null

  validation {
    condition     = var.assignable_scopes == null || (length(coalesce(var.assignable_scopes, [])) > 0 && alltrue([for s in coalesce(var.assignable_scopes, []) : can(regex("(?i)^/subscriptions/[0-9a-f-]+(/resourceGroups/[^/]+)?$", s))]))
    error_message = "assignable_scopes must be a non-empty list of subscription or resource group IDs."
  }
}

variable "include_soft_delete_purge" {
  description = "Include purge of soft-deleted Key Vaults and App Configuration stores in the subscription role, as the least-privilege module does by default."
  type        = bool
  default     = true
}

variable "roles" {
  description = "OPTIONAL: Which roles to create. Defaults to all of them."
  type        = set(string)
  default     = ["deployer", "deployer_subscription", "deployer_network", "subnet_join", "cluster_node", "deployer_storage", "deployer_capacity_reservation", "deployer_encryption", "deployer_encryption_key", "operator"]

  validation {
    condition     = length(setsubtract(var.roles, ["deployer", "deployer_subscription", "deployer_network", "subnet_join", "cluster_node", "deployer_storage", "deployer_capacity_reservation", "deployer_encryption", "deployer_encryption_key", "operator"])) == 0
    error_message = "roles may contain only: deployer, deployer_subscription, deployer_network, subnet_join, cluster_node, deployer_storage, deployer_capacity_reservation, deployer_encryption, deployer_encryption_key, operator."
  }
}
