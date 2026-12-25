#MIT License

#Copyright (c) 2026 Qumulo, Inc.

#Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the Software), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:

#The above copyright notice and this permission notice shall be included in all
#copies or substantial portions of the Software.

#THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
#IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
#FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
#AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
#LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
#OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
#SOFTWARE.

#Intentionally not `ephemeral = true`: this module reads the value (regex-matching it as an ARM
#ID, a Key Vault URI, or a plaintext password, then looking up the vault by name) before ever
#passing it to the provider. That detection/lookup path cannot work with an ephemeral value --
#ephemeral values are only permitted in write-only resource arguments, not in the `name`/`count`
#style arguments this module's Key Vault resolution depends on. sensitive = true already keeps it
#out of logs/plan output and satisfies the provider's write-only admin_password argument.
variable "admin_pwd_or_keyvault_secret_id" {
  type        = string
  sensitive   = true
  description = "Provide either a plaintext administrator password, the resource ID of an Azure Key Vault secret (<key_vault_resource_id>/secrets/<secret_name>), or a Key Vault secret URI (https://<vault>.vault.azure.net/secrets/<secret_name>/<version>). The URI's optional /<version> segment is accepted but ignored -- Terraform always reads the secret's current/latest version, even if an older version is named. This value is write-only, so Terraform never stores it in state, but its current value is resupplied to the provider on every apply that touches this resource (not just creation), since node/vm_type changes must authenticate to the existing cluster with it. It does NOT itself rotate an already-running cluster's password -- use the Qumulo UI or qumulo-cli to change the password after creation, and update the Key Vault secret (or vice versa) any time you do, to keep the two in sync for future applies. WARNING: there is no pre-flight check that this value matches the existing cluster's actual password -- if it has drifted out of sync, an apply that needs to authenticate to an existing cluster (e.g. scaling, vm_type changes) can fail partway through without automatic cleanup. Verify the two match before applying changes to an existing cluster."

  validation {
    condition = (
      # Option A: Valid Azure Key Vault secret ARM resource ID
      can(regex("^/subscriptions/[0-9a-fA-F-]+/resourceGroups/[^/]+/providers/Microsoft\\.KeyVault/vaults/[^/]+/secrets/[^/]+$", var.admin_pwd_or_keyvault_secret_id)) ||

      # Option B: Valid Azure Key Vault secret URI, e.g. https://<vault>.vault.azure.net/secrets/<name>/<version>
      # This is the form shown in the Azure Portal and by `az keyvault secret show`.
      can(regex("^https://[a-zA-Z0-9-]+\\.vault\\.(azure\\.net|usgovcloudapi\\.net)/secrets/[a-zA-Z0-9-]+(/[a-zA-Z0-9]+)?/?$", var.admin_pwd_or_keyvault_secret_id)) ||

      # Option C: Plaintext Password Criteria
      # Must not resemble a URL or resource ID (a common copy-paste mistake that would otherwise be
      # silently treated as a literal password). Azure VMs require 6-72 characters containing at
      # least 3 of: lowercase, uppercase, number, special character.
      (
        !can(regex("^(https?://|/subscriptions/)", var.admin_pwd_or_keyvault_secret_id)) &&
        length(var.admin_pwd_or_keyvault_secret_id) >= 8 &&
        length(var.admin_pwd_or_keyvault_secret_id) <= 72 &&
        (
          (can(regex("[a-z]", var.admin_pwd_or_keyvault_secret_id)) ? 1 : 0) +
          (can(regex("[A-Z]", var.admin_pwd_or_keyvault_secret_id)) ? 1 : 0) +
          (can(regex("[0-9]", var.admin_pwd_or_keyvault_secret_id)) ? 1 : 0) +
          (can(regex("[^a-zA-Z0-9]", var.admin_pwd_or_keyvault_secret_id)) ? 1 : 0)
        ) >= 3
      )
    )
    error_message = "The admin_pwd_or_keyvault_secret_id must be a valid Azure Key Vault secret resource ID (/subscriptions/.../vaults/<vault>/secrets/<secret>), a Key Vault secret URI (https://<vault>.vault.azure.net/secrets/<secret>/<version>), or a plaintext password that is 8-72 characters long containing at least 3 of: lowercase letter, uppercase letter, number, special character. A value starting with http(s):// or /subscriptions/ that doesn't match either reference format is rejected rather than used as a literal password."
  }
}

variable "air_gapped" {
  description = "OPTIONAL: Set true when the cluster's subnet cannot reach Qumulo Nexus or MissionQ. The cluster is then not registered with Nexus, so Threat Detection is unavailable. The machine that runs Terraform still needs to reach Nexus: the provider copies the Qumulo Core packages from there into a storage account named after deployment_unique_name, and the nodes install from it. Setting this back to false registers the cluster on the next apply. See \"Restricted networks\" in the README."
  type        = bool
  default     = null
}

variable "allow_cidrs" {
  description = "OPTIONAL: CIDR blocks allowed to access the cluster, in addition to the VirtualNetwork service tag (the VNet, peered VNets, and VPN or ExpressRoute on-premises ranges), which Azure always allows. Defaults to the cluster subnet's address prefixes. Doesn't block other clients on those networks: see \"Limiting which networks can reach the cluster\" in the README."
  type        = list(string)
  default     = null
  nullable    = true
}

variable "appconfig_private_dns_zone_id" {
  description = "OPTIONAL: Full resource ID of the privatelink.azconfig.io (public cloud) or privatelink.azconfig.azure.us (US Government) private DNS zone. When set, the wrapper creates the App Configuration endpoint's A record in this zone after the cluster deploys. Requires create_appconfig_private_endpoint. Must share a subscription with the other zone variables. Leave null when an external DNS system consumes the private_endpoints output instead."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.appconfig_private_dns_zone_id == null || var.create_appconfig_private_endpoint
    error_message = "appconfig_private_dns_zone_id requires create_appconfig_private_endpoint = true."
  }

  validation {
    condition = var.appconfig_private_dns_zone_id == null || (
      can(regex("^/subscriptions/[0-9a-fA-F-]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/privateDnsZones/[^/]+$", var.appconfig_private_dns_zone_id)) &&
      endswith(var.appconfig_private_dns_zone_id, var.azure_environment == "usgovernment" ? "privatelink.azconfig.azure.us" : "privatelink.azconfig.io")
    )
    error_message = "appconfig_private_dns_zone_id must be a full private DNS zone resource ID for the App Configuration privatelink zone matching azure_environment (privatelink.azconfig.io for public, privatelink.azconfig.azure.us for usgovernment)."
  }

  validation {
    condition = var.appconfig_private_dns_zone_id == null || (
      (var.blob_private_dns_zone_id == null || split("/", var.appconfig_private_dns_zone_id)[2] == split("/", var.blob_private_dns_zone_id)[2]) &&
      (var.keyvault_private_dns_zone_id == null || split("/", var.appconfig_private_dns_zone_id)[2] == split("/", var.keyvault_private_dns_zone_id)[2])
    )
    error_message = "appconfig_private_dns_zone_id must be in the same subscription as the other private DNS zone variables (the wrapper uses one aliased DNS provider)."
  }
}

variable "availability_zones" {
  description = "OPTIONAL: Availability zones for deployment, e.g. [\"1\", \"2\", \"3\"]. Omit for zoneless regions. Zone support is validated dynamically by the provider."
  type        = list(string)
  default     = null
  nullable    = true
}

variable "azure_environment" {
  description = "OPTIONAL: Azure cloud environment (\"public\" or \"usgovernment\") for the qumulo, azurerm, and azapi providers."
  type        = string
  default     = "public"
  nullable    = false

  validation {
    condition     = contains(["public", "usgovernment"], var.azure_environment)
    error_message = "azure_environment must be either \"public\" or \"usgovernment\"."
  }
}

variable "azure_subscription_id" {
  description = "Azure subscription ID. Required -- the qumulo provider only falls back to the ARM_SUBSCRIPTION_ID environment variable, not the active Azure CLI context, so `az login` alone is not sufficient. Set this explicitly (or export ARM_SUBSCRIPTION_ID and pass it through as this variable's value)."
  type        = string
  nullable    = false
}

variable "blob_private_dns_zone_id" {
  description = "OPTIONAL: Full resource ID of the privatelink.blob.core.windows.net (public cloud) or privatelink.blob.core.usgovcloudapi.net (US Government) private DNS zone. When set, the wrapper creates one A record per storage-account private endpoint in this zone after the cluster deploys. Requires create_storage_private_endpoint. Must share a subscription with keyvault_private_dns_zone_id. Leave null when an external DNS system (e.g. Infoblox) consumes the private_endpoints output instead."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.blob_private_dns_zone_id == null || var.create_storage_private_endpoint
    error_message = "blob_private_dns_zone_id requires create_storage_private_endpoint = true."
  }

  validation {
    condition = var.blob_private_dns_zone_id == null || (
      can(regex("^/subscriptions/[0-9a-fA-F-]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/privateDnsZones/[^/]+$", var.blob_private_dns_zone_id)) &&
      endswith(var.blob_private_dns_zone_id, var.azure_environment == "usgovernment" ? "privatelink.blob.core.usgovcloudapi.net" : "privatelink.blob.core.windows.net")
    )
    error_message = "blob_private_dns_zone_id must be a full private DNS zone resource ID for the blob privatelink zone matching azure_environment (privatelink.blob.core.windows.net for public, privatelink.blob.core.usgovcloudapi.net for usgovernment)."
  }
}

variable "capacity_reservation_group_id" {
  description = "OPTIONAL: Full resource ID of an Azure capacity reservation group (/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/capacityReservationGroups/<name>; case-insensitive). Every node VM the provider creates after this is set -- cluster create, scale-out, and node replacement -- is associated with the group, and Azure matches each to the group's reservation for its VM size and availability zone. Existing nodes are never re-associated, so adding, changing, or removing this is an in-place change that only affects node VMs created later. The group needs a reservation for the cluster's vm_type in each availability zone the cluster uses, and changing vm_type needs a reservation for the new size first. The provisioner VM never uses the group. The deploying identity needs Microsoft.Compute/capacityReservationGroups/deploy/action on the group. Requires provider 1.4.26 or later."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.capacity_reservation_group_id == null || can(regex("(?i)^/subscriptions/[0-9a-f-]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/capacityReservationGroups/[^/]+$", var.capacity_reservation_group_id))
    error_message = "capacity_reservation_group_id must be a full capacity reservation group resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/capacityReservationGroups/<name>."
  }
}

variable "cluster_fqdn" {
  description = "OPTIONAL: Fully qualified domain name for Qumulo Core authoritative DNS. When set, the cluster answers DNS queries with floating IPs."
  type        = string
  default     = null
  nullable    = true
  validation {
    condition     = var.cluster_fqdn == null || can(regex("^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$", var.cluster_fqdn))
    error_message = "The fqdn must use lowercase, start and end with letters only, and may contain . and -"
  }
}

variable "cluster_name" {
  description = "Name of the Qumulo cluster as it appears in qfsd and the UI (2-15 characters; case preserved; dash allowed if not first or last character)."
  type        = string
  nullable    = false
}

variable "cluster_node_identity_id" {
  description = "OPTIONAL: Resource ID of a user-assigned managed identity for cluster nodes. If omitted, the provider creates one. tools/least-privilege grants it the roles it needs."
  type        = string
  default     = null
  nullable    = true
}

variable "cluster_product_type" {
  description = "Cluster storage product type (immutable after creation). HOT: Optimized for frequently accessed data. COLD: Optimized for archival/infrequently accessed data."
  type        = string
  nullable    = false

  validation {
    condition     = contains(["HOT", "COLD"], var.cluster_product_type)
    error_message = "cluster_product_type must be either \"HOT\" or \"COLD\"."
  }
}

variable "cluster_stall_window" {
  description = "OPTIONAL: How long the provisioner lets the cluster report no change at all before it gives up on a node addition, removal, or replacement -- a duration such as \"20m\", \"45m\" or \"2h\". Passed to the qumulo provider's cluster_stall_window; null keeps the provider default of 20m. This bounds silence, not work: while quorum, membership, or the restriper keep changing, the operation runs for as long as it needs, so there is no overall maximum. Raise it for clusters whose membership changes settle slowly. The provider refuses values under 1m and warns under 5m: a short window can abandon an apply partway through an operation that was still progressing, leaving the cluster mid-change. Requires provider 1.4.14 or later."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.cluster_stall_window == null || can(regex("^([0-9]+(\\.[0-9]+)?[hms])+$", var.cluster_stall_window))
    error_message = "cluster_stall_window must be a duration made of numbers with h, m, or s units, such as \"20m\", \"90s\" or \"1h30m\", or null for the provider default of 20m."
  }
}

variable "cluster_uuid" {
  description = "OPTIONAL: UUID of an existing Qumulo cluster to import/adopt, for the rare case where the cluster's UUID cannot be auto-recovered. Leave null for new deployments."
  type        = string
  default     = null
  nullable    = true
}

variable "cluster_version" {
  description = "OPTIONAL: Qumulo software version. Defaults to latest. Immutable after creation. Upgrade version via cluster UI/API."
  type        = string
  default     = null
  nullable    = true
}

variable "create_appconfig_private_endpoint" {
  description = "OPTIONAL: Have the provider create a private endpoint for the App Configuration store, with no DNS attachment and public network access left on (see create_storage_private_endpoint for the deployment mode). Leave false for environments that reach App Configuration over its public endpoint. To have the provider register the endpoint in a private DNS zone, also set private_link_appconfig_dns_zone_id."
  type        = bool
  default     = false
  nullable    = false
}

variable "create_keyvault_private_endpoint" {
  description = "OPTIONAL: Have the provider create a private endpoint for the Key Vault, with no DNS attachment and public network access left on (see create_storage_private_endpoint for the deployment mode). Conflicts with key_vault_id -- a customer-managed vault's networking belongs to the customer. To have the provider register the endpoint in a private DNS zone, also set private_link_keyvault_dns_zone_id."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = !(var.create_keyvault_private_endpoint && var.key_vault_id != null)
    error_message = "create_keyvault_private_endpoint conflicts with key_vault_id: a customer-managed vault's private endpoints and network access are managed outside this deployment."
  }
}

variable "create_storage_private_endpoint" {
  description = "OPTIONAL: Enable the private-endpoint deployment mode for the cluster's storage accounts: the provider creates one private endpoint per storage account with no DNS attachment and leaves public network access on; the wrapper then, optionally, creates private DNS records and a public-access lockdown post-deployment (see the blob_/keyvault_/appconfig_private_dns_zone_id and disable_public_network_access_post_deploy variables). Selection is per resource: create_keyvault_private_endpoint and create_appconfig_private_endpoint control the other two services independently, so an environment can put storage and Key Vault behind private endpoints while App Configuration stays public."
  type        = bool
  default     = false
  nullable    = false
}

variable "custom_image_id" {
  description = "OPTIONAL: Custom VM image resource ID for cluster nodes. If omitted, the default Qumulo image (Ubuntu) is used. Also used for the provisioner instance -- there is no separate provisioner_custom_image_id; the provisioner always gets the same image as the cluster nodes. Mutually exclusive with marketplace_image and provisioner_marketplace_image."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = !(var.custom_image_id != null && var.marketplace_image != null)
    error_message = "Set only one of custom_image_id or marketplace_image for cluster nodes, not both."
  }

  validation {
    condition     = !(var.custom_image_id != null && var.provisioner_marketplace_image != null)
    error_message = "custom_image_id now also supplies the provisioner's image (there is no separate provisioner_custom_image_id), so it conflicts with provisioner_marketplace_image. Set only one."
  }
}

variable "deletion_protection" {
  description = "Protects the cluster's VMs and storage accounts from deletion with CanNotDelete management locks."
  type        = bool
  default     = true
}

variable "deployment_name" {
  description = "Lowercase seed for Azure resource names (2-15 characters: lowercase letters, digits, interior hyphens)."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]{0,13}[a-z0-9])?$", var.deployment_name))
    error_message = "deployment_name must be 2-15 characters: lowercase letters, digits, and interior hyphens only."
  }
}

variable "disable_appconfig_public_network_access" {
  description = "OPTIONAL: Disable public network access to the App Configuration store the provider creates, while the cluster is being created. Requires private_link_appconfig_dns_zone_id. Not tested with a cluster create, and may fail there. Read only at cluster creation: changing it on an existing cluster changes nothing in Azure. To close public access as the last step of an apply instead, see disable_public_network_access_post_deploy."
  type        = bool
  default     = null
  nullable    = true

  validation {
    condition     = var.disable_appconfig_public_network_access != true || var.private_link_appconfig_dns_zone_id != null
    error_message = "disable_appconfig_public_network_access requires private_link_appconfig_dns_zone_id: without a private DNS zone the cluster cannot reach the App Configuration store once its public access is off."
  }
}

variable "disable_keyvault_public_network_access" {
  description = "OPTIONAL: Disable public network access to the Key Vault the provider creates, while the cluster is being created. Requires private_link_keyvault_dns_zone_id. Terraform must then run from a network that reaches the Key Vault's private endpoint. Read only at cluster creation: changing it on an existing cluster changes nothing in Azure. To close public access as the last step of an apply instead, see disable_public_network_access_post_deploy."
  type        = bool
  default     = null
  nullable    = true

  validation {
    condition     = var.disable_keyvault_public_network_access != true || var.private_link_keyvault_dns_zone_id != null
    error_message = "disable_keyvault_public_network_access requires private_link_keyvault_dns_zone_id: without a private DNS zone the cluster cannot reach the Key Vault once its public access is off."
  }
}

variable "disable_public_network_access_post_deploy" {
  description = "OPTIONAL: Disable public network access on the storage accounts, the Key Vault, and the App Configuration store, as the last step of the apply, after the wrapper's Azure Private DNS records and zone links exist. Applies only to services whose create_*_private_endpoint flag is set, and only when the wrapper manages their Azure Private DNS records (each enabled service requires its zone variable): the wrapper only closes public paths whose private replacements it created itself. On the external-DNS path (e.g. Infoblox), disable public access from your own tooling using the private_endpoints output -- each entry carries the target_resource_id to PATCH -- once your DNS serves the records."
  type        = bool
  default     = false
  nullable    = false

  validation {
    condition     = !var.disable_public_network_access_post_deploy || var.create_storage_private_endpoint || var.create_keyvault_private_endpoint || var.create_appconfig_private_endpoint
    error_message = "disable_public_network_access_post_deploy requires at least one create_*_private_endpoint flag: the wrapper only closes public paths whose private replacements exist."
  }

  validation {
    condition = !var.disable_public_network_access_post_deploy || (
      (!var.create_storage_private_endpoint || var.blob_private_dns_zone_id != null) &&
      (!var.create_keyvault_private_endpoint || var.keyvault_private_dns_zone_id != null) &&
      (!var.create_appconfig_private_endpoint || var.appconfig_private_dns_zone_id != null)
    )
    error_message = "disable_public_network_access_post_deploy requires the wrapper to manage Azure Private DNS for every selected service: each enabled create_*_private_endpoint flag needs its matching blob_, keyvault_, or appconfig_private_dns_zone_id, in place of any private_link_*_dns_zone_id. On the external-DNS path, disable public access from your own tooling using the private_endpoints output once your DNS serves the records."
  }
}

variable "disk_encryption_set_id" {
  description = "OPTIONAL: Resource ID of the disk encryption set that encrypts every node disk, the provisioner's disk, and the NeuralSearch appliance's disk with the key in key_vault_key_id. Required with that key, and set only with it. It cannot be added or changed after the first apply. tools/least-privilege makes the set and prints its ID. See the README."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.disk_encryption_set_id == null || can(regex("(?i)^/subscriptions/[0-9a-f-]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/diskEncryptionSets/[^/]+$", var.disk_encryption_set_id))
    error_message = "disk_encryption_set_id must be a disk encryption set resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/diskEncryptionSets/<name>."
  }
}

variable "floating_ip_count" {
  description = "OPTIONAL: Number of floating IPs to assign to the cluster. Must be 0 (disabled) or between 3 and 100. Requires networking_mode \"host_managed\". Once a count has been applied, omitting this attribute keeps the previous value -- set it to 0 explicitly to remove floating IPs."
  type        = number
  default     = 3
  nullable    = false

  validation {
    condition     = var.floating_ip_count == 0 || (var.floating_ip_count >= 3 && var.floating_ip_count <= 100)
    error_message = "floating_ip_count must be 0, or between 3 and 100."
  }
}

variable "hooks_apply_watch" {
  description = "OPTIONAL: Print progress during `terraform apply`: the VMs as they appear, the provisioner's status, and, while a hook is wired, the hooks' \"[<hook_name>] ...\" lines from the VMs' boot-diagnostics serial logs. Needs the az CLI, logged in; the hook lines also need curl for the bash edition and the right to read boot diagnostics, which tools/least-privilege grants. See hooks-watch.tf. Set false to opt out."
  type        = bool
  default     = true
}

variable "hooks_watch_shell" {
  description = "OPTIONAL: Which shell runs the apply-side progress watch (see hooks_apply_watch): \"bash\" on Linux and macOS, \"powershell\" (Windows PowerShell 5.1) or \"pwsh\" (PowerShell 7) on Windows. Null picks powershell when Terraform runs on Windows and bash otherwise."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.hooks_watch_shell == null || contains(["bash", "powershell", "pwsh"], var.hooks_watch_shell)
    error_message = "hooks_watch_shell must be \"bash\", \"powershell\", \"pwsh\", or null for automatic selection."
  }
}

variable "key_vault_id" {
  description = "OPTIONAL: Full Azure resource ID of a customer-managed Key Vault. If omitted, the provider creates one."
  type        = string
  default     = null
  nullable    = true
}

variable "key_vault_key_id" {
  description = "OPTIONAL: Resource ID of a Key Vault key, without a key version, that encrypts every node disk, the provisioner's disk, the NeuralSearch appliance's disk, and the storage accounts that hold the cluster's data. Null keeps Microsoft-managed keys. Set it together with disk_encryption_set_id and storage_encryption_identity_id, before the first apply: it cannot be added to an existing cluster or changed. For a cluster adopted from azure-terraform-cnq, leave all three null. Separate from key_vault_id, the vault that holds the cluster's secrets. See the README."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.key_vault_key_id == null || can(regex("(?i)^/subscriptions/[0-9a-f-]+/resourceGroups/[^/]+/providers/Microsoft\\.KeyVault/vaults/[^/]+/keys/[^/]+$", var.key_vault_key_id))
    error_message = "key_vault_key_id must be a Key Vault key resource ID without a key version: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.KeyVault/vaults/<vault>/keys/<key>."
  }

  validation {
    condition = (
      (var.key_vault_key_id == null) == (var.disk_encryption_set_id == null) &&
      (var.key_vault_key_id == null) == (var.storage_encryption_identity_id == null)
    )
    error_message = "Set key_vault_key_id, disk_encryption_set_id, and storage_encryption_identity_id together, or leave all three null. To use your own key, take all three from the wrapper_tfvars output of tools/least-privilege, or make the set and the identity by hand as its PERMISSIONS.md describes. For a cluster adopted from azure-terraform-cnq, leave all three null."
  }
}

variable "keyvault_private_dns_zone_id" {
  description = "OPTIONAL: Full resource ID of the privatelink.vaultcore.azure.net (public cloud) or privatelink.vaultcore.usgovcloudapi.net (US Government) private DNS zone. When set, the wrapper creates an A record for the Key Vault private endpoint in this zone after the cluster deploys. Requires create_keyvault_private_endpoint. Must share a subscription with blob_private_dns_zone_id. Leave null when an external DNS system consumes the private_endpoints output instead."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.keyvault_private_dns_zone_id == null || var.create_keyvault_private_endpoint
    error_message = "keyvault_private_dns_zone_id requires create_keyvault_private_endpoint = true."
  }

  validation {
    condition = var.keyvault_private_dns_zone_id == null || (
      can(regex("^/subscriptions/[0-9a-fA-F-]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/privateDnsZones/[^/]+$", var.keyvault_private_dns_zone_id)) &&
      endswith(var.keyvault_private_dns_zone_id, var.azure_environment == "usgovernment" ? "privatelink.vaultcore.usgovcloudapi.net" : "privatelink.vaultcore.azure.net")
    )
    error_message = "keyvault_private_dns_zone_id must be a full private DNS zone resource ID for the Key Vault privatelink zone matching azure_environment (privatelink.vaultcore.azure.net for public, privatelink.vaultcore.usgovcloudapi.net for usgovernment)."
  }

  validation {
    condition = var.keyvault_private_dns_zone_id == null || var.blob_private_dns_zone_id == null || (
      split("/", var.keyvault_private_dns_zone_id)[2] == split("/", var.blob_private_dns_zone_id)[2]
    )
    error_message = "keyvault_private_dns_zone_id and blob_private_dns_zone_id must be in the same subscription (the wrapper uses one aliased DNS provider)."
  }
}

variable "location" {
  description = "Azure region for deployment"
  type        = string
  nullable    = false
}

variable "manage_dns_zone_vnet_links" {
  description = "OPTIONAL: When the blob_/keyvault_/appconfig_private_dns_zone_id variables are set, link those zones to the cluster VNet -- strictly after their records exist, so in-VNet resolution never sees an empty privatelink zone. Set false when the zones are already linked to this VNet (shared hub zones, or a second cluster in the same VNet); the pre-linked hazard in the README then applies. No effect when the zone variables are unset."
  type        = bool
  default     = true
  nullable    = false
}

variable "marketplace_image" {
  description = "OPTIONAL: Azure Marketplace image specification for cluster nodes."
  type = list(object({
    publisher = string
    offer     = string
    sku       = string
    version   = string
  }))
  default  = null
  nullable = true
}

variable "naming" {
  description = "OPTIONAL: Custom naming templates for Azure resources."
  type = list(object({
    storage_account = optional(string)
    vm_name         = optional(string)
  }))
  default  = null
  nullable = true
}

variable "networking_mode" {
  description = "OPTIONAL: Network management mode for cluster nodes (\"host_managed\" default or \"qumulo_managed\")."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.networking_mode == null || contains(["host_managed", "qumulo_managed"], var.networking_mode)
    error_message = "networking_mode must be null, \"host_managed\", or \"qumulo_managed\"."
  }
}

variable "nexus_account_id" {
  description = "OPTIONAL: Qumulo Nexus organization ID to onboard newly-created clusters to. Omit to let the provider auto-resolve the organization from the token's binding."
  type        = number
  default     = null
  nullable    = true
}

variable "nexus_api_token_or_keyvault_secret_id" {
  description = "REQUIRED unless QUMULO_NEXUS_API_TOKEN is set in the environment: the qumulo provider refuses to run without a Nexus API token (since provider 1.4.24). Qumulo Nexus API token, provided as plaintext, an Azure Key Vault secret resource ID (<key_vault_resource_id>/secrets/<secret_name>), or a Key Vault secret URI (https://<vault>.vault.azure.net/secrets/<secret_name>/<version>). Resolved the same way as admin_pwd_or_keyvault_secret_id -- see that variable for the URI-version caveat. The provider auto-mints a per-cluster Nexus registration key and onboards new clusters to Nexus Fleet automatically. Null is accepted only so the token can come from QUMULO_NEXUS_API_TOKEN instead; with neither, plan fails with \"Missing Nexus API token\". Best practice is to store the token (it is long-lived) in Key Vault and reference it here rather than passing plaintext."
  type        = string
  sensitive   = true
  default     = null
  nullable    = true

  validation {
    condition = (
      var.nexus_api_token_or_keyvault_secret_id == null ||

      # Option A: Valid Azure Key Vault secret ARM resource ID
      can(regex("^/subscriptions/[0-9a-fA-F-]+/resourceGroups/[^/]+/providers/Microsoft\\.KeyVault/vaults/[^/]+/secrets/[^/]+$", var.nexus_api_token_or_keyvault_secret_id)) ||

      # Option B: Valid Azure Key Vault secret URI, e.g. https://<vault>.vault.azure.net/secrets/<name>/<version>
      can(regex("^https://[a-zA-Z0-9-]+\\.vault\\.(azure\\.net|usgovcloudapi\\.net)/secrets/[a-zA-Z0-9-]+(/[a-zA-Z0-9]+)?/?$", var.nexus_api_token_or_keyvault_secret_id)) ||

      # Option C: Plaintext Nexus API token -- these are fixed-length (80 characters); reject
      # anything that looks like a copy-paste mistake (a URL or resource ID) rather than silently
      # treating it as a literal token.
      (
        !can(regex("^(https?://|/subscriptions/)", var.nexus_api_token_or_keyvault_secret_id)) &&
        length(var.nexus_api_token_or_keyvault_secret_id) == 80
      )
    )
    error_message = "The nexus_api_token_or_keyvault_secret_id must be a valid Azure Key Vault secret resource ID (/subscriptions/.../vaults/<vault>/secrets/<secret>), a Key Vault secret URI (https://<vault>.vault.azure.net/secrets/<secret>/<version>), or a plaintext Nexus API token (exactly 80 characters). A value starting with http(s):// or /subscriptions/ that doesn't match either reference format is rejected rather than used as a literal token."
  }
}

variable "node_count" {
  description = "Number of nodes in the cluster. Valid values: 1 (single node), or 3-24. 2 is not supported, and 4 requires a single availability zone."
  type        = number
  nullable    = false
}

variable "node_hooks_files" {
  description = "OPTIONAL: Advanced use only. Filenames (relative to the hooks/ directory) spliced into each node's boot script at the pre-run (before first network operation) / post-run (after qumulo-core install) anchors. Runs only on first boot. Use pre_run_files / post_run_files to chain several hooks: their contents are inlined in list order into the single anchor. pre_run_file / post_run_file remain as the single-file forms. override_file replaces the entire node boot script."
  type = object({
    pre_run_file   = optional(string)
    pre_run_files  = optional(list(string))
    post_run_file  = optional(string)
    post_run_files = optional(list(string))
    override_file  = optional(string)
  })

  validation {
    condition = var.node_hooks_files == null || (
      !(var.node_hooks_files.pre_run_file != null && var.node_hooks_files.pre_run_files != null) &&
      !(var.node_hooks_files.post_run_file != null && var.node_hooks_files.post_run_files != null)
    )
    error_message = "Set pre_run_file or pre_run_files, not both (and likewise for post_run); the plural form is the singular's list equivalent."
  }
  default  = null
  nullable = true
}

variable "node_replacement_when_changed" {
  description = "OPTIONAL: A pure change-trigger, not a real setting -- the value itself is never inspected. Leave it at its default and this does nothing. When you edit it to a new value (e.g. today's date, a short note, an incrementing number) with no other change, the provider replaces every node, with the same vm_type and node_count, exactly as if you had changed vm_type: it creates all the new nodes, moves the cluster to them in one step, then deletes the old ones. The cluster keeps its data, but node IP addresses change, and until the old nodes are gone you need quota and free subnet addresses for twice the node count. Use it to force a rebuild for reasons Terraform can't otherwise detect from your configuration -- for example, adopting an underlying disk-layout or tunable fix that only takes effect on newly-built nodes. Requires a provider version that ships node_replacement_when_changed on qumulo_filesystem_azure; check versions.tf."
  type        = string
  default     = null
  nullable    = true
}

variable "node_tags" {
  description = "OPTIONAL: Tag values that differ per node, for a patching tool that selects VMs by tag. Each key maps to a list with at least node_count values: the first node VM gets the first value, the second node VM the second, and so on, in place of the tags value for that key. Only node VMs get them; every other resource keeps the tags value, so set the key in tags too, with a value that no node uses. A change retags the node VMs in place. See \"Staggering node maintenance windows\" in the README."
  type        = map(list(string))
  default     = null
  nullable    = true
}

variable "ns_allow_cidrs" {
  description = "OPTIONAL: CIDR blocks allowed to reach the NeuralSearch UI on TCP 443, in addition to the VirtualNetwork service tag (the VNet, peered VNets, and VPN or ExpressRoute on-premises ranges), which Azure always allows. Null adds no other ranges."
  type        = list(string)
  default     = null
  nullable    = true
}

variable "ns_provision" {
  description = "OPTIONAL: Deploy a Qumulo NeuralSearch appliance VM for this cluster, in the cluster's VNet and subnet and in a separate resource group (see ns_resource_group_name). Requires qumulo provider 1.4.26 or later."
  type        = bool
  default     = false
  nullable    = false
}

variable "ns_resource_group_name" {
  description = "OPTIONAL: Resource group for the NeuralSearch appliance. Null keeps the provider default, <resource_group_name>-search. The provider creates the group if it does not exist; an existing group must be in the cluster's region. Changing it replaces the appliance. It must not be the cluster's resource group."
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

variable "ns_vm_type" {
  description = "OPTIONAL: Azure VM size for the NeuralSearch appliance. Null keeps the provider default, Standard_D16as_v5."
  type        = string
  default     = null
  nullable    = true
}

variable "nsg_allow_ingress_icmp" {
  description = "OPTIONAL: Enable ICMP ingress in the NSG rules the provider creates, for network diagnostics."
  type        = bool
  default     = false
}

variable "package_url" {
  description = "OPTIONAL: URL of the qumulo-core package the nodes install, in place of the one Qumulo Nexus serves for cluster_version. The nodes download it directly, so the cluster's subnet must reach the URL. Requires cluster_version. Setting it also skips the plan-time check that cluster_version is a released version. A presigned URL carries a credential, so the value is sensitive here and reaches the provider's write-only package_url, which never stores it in state."
  type        = string
  default     = null
  nullable    = true
  sensitive   = true
}

variable "persistent_storage_resource_group" {
  description = "OPTIONAL: For clusters adopted from azure-terraform-cnq only: the resource group where that cluster's persistent storage accounts already live, when it differs from resource_group_name. It does not place anything: a new cluster's storage accounts and Key Vault are always created in resource_group_name. Leave it null for a new cluster; setting it there makes later updates and destroy look for the accounts in the wrong group and refuse to run."
  type        = string
  default     = null
  nullable    = true
}

variable "private_link_appconfig_dns_zone_id" {
  description = "OPTIONAL: Resource ID of the privatelink.azconfig.io private DNS zone. The provider registers the App Configuration private endpoint in this zone. Requires create_appconfig_private_endpoint = true, and the zone must already be linked to the cluster VNet. Use either this or appconfig_private_dns_zone_id, where the wrapper writes the record after the cluster deploys."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.private_link_appconfig_dns_zone_id == null || var.create_appconfig_private_endpoint
    error_message = "private_link_appconfig_dns_zone_id requires create_appconfig_private_endpoint = true. Provider 1.4.13 and later no longer create the endpoint from the zone ID alone; an existing cluster keeps its endpoint when you add the flag."
  }

  validation {
    condition     = var.private_link_appconfig_dns_zone_id == null || var.appconfig_private_dns_zone_id == null
    error_message = "Set only one of private_link_appconfig_dns_zone_id (the provider registers the endpoint in the zone) or appconfig_private_dns_zone_id (the wrapper writes the record)."
  }
}

variable "private_link_keyvault_dns_zone_id" {
  description = "OPTIONAL: Resource ID of the privatelink.vaultcore.azure.net private DNS zone. The provider registers the Key Vault private endpoint in this zone. Requires create_keyvault_private_endpoint = true, and the zone must already be linked to the cluster VNet. Use either this or keyvault_private_dns_zone_id, where the wrapper writes the record after the cluster deploys."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.private_link_keyvault_dns_zone_id == null || var.create_keyvault_private_endpoint
    error_message = "private_link_keyvault_dns_zone_id requires create_keyvault_private_endpoint = true. Provider 1.4.13 and later no longer create the endpoint from the zone ID alone; an existing cluster keeps its endpoint when you add the flag."
  }

  validation {
    condition     = var.private_link_keyvault_dns_zone_id == null || var.keyvault_private_dns_zone_id == null
    error_message = "Set only one of private_link_keyvault_dns_zone_id (the provider registers the endpoint in the zone) or keyvault_private_dns_zone_id (the wrapper writes the record)."
  }
}

variable "provider_timeout_minutes" {
  description = "The default timeout (in minutes) applied to any of create/update/delete not individually overridden by provider_create_timeout_minutes / provider_update_timeout_minutes / provider_delete_timeout_minutes below."
  type        = number
  default     = 30
  nullable    = false
}

variable "provider_create_timeout_minutes" {
  description = "OPTIONAL: Timeout override (in minutes) for cluster creation. Defaults to provider_timeout_minutes if unset. The provider's own built-in default (used only if the whole timeouts block were omitted) is 90 minutes."
  type        = number
  default     = null
  nullable    = true
}

variable "provider_update_timeout_minutes" {
  description = "OPTIONAL: Timeout override (in minutes) for cluster updates (e.g. scaling, vm_type changes). Defaults to provider_timeout_minutes if unset. The provider's own built-in default (used only if the whole timeouts block were omitted) is 60 minutes."
  type        = number
  default     = null
  nullable    = true
}

variable "provider_delete_timeout_minutes" {
  description = "OPTIONAL: Timeout override (in minutes) for cluster deletion. Defaults to provider_timeout_minutes if unset. The provider's own built-in default (used only if the whole timeouts block were omitted) is 30 minutes."
  type        = number
  default     = null
  nullable    = true
}

variable "provisioner_hooks_files" {
  description = "OPTIONAL: Advanced use only. Filenames (relative to the hooks/ directory) spliced into the provisioner's boot script at pre_run_file (after deployment variables are set) / post_run_file (after the cluster is formed and configured) anchors. override_file replaces the entire provisioner boot script. Use pre_run_files / post_run_files to chain several hooks: their contents are inlined in list order into the single anchor."
  type = object({
    pre_run_file   = optional(string)
    pre_run_files  = optional(list(string))
    post_run_file  = optional(string)
    post_run_files = optional(list(string))
    override_file  = optional(string)
  })

  validation {
    condition = var.provisioner_hooks_files == null || (
      !(var.provisioner_hooks_files.pre_run_file != null && var.provisioner_hooks_files.pre_run_files != null) &&
      !(var.provisioner_hooks_files.post_run_file != null && var.provisioner_hooks_files.post_run_files != null)
    )
    error_message = "Set pre_run_file or pre_run_files, not both (and likewise for post_run); the plural form is the singular's list equivalent."
  }
  default  = null
  nullable = true
}

variable "provisioner_identity_id" {
  description = "OPTIONAL: Resource ID of a user-assigned managed identity for the provisioner VM. If omitted, the provider creates one. tools/least-privilege grants it the roles it needs."
  type        = string
  default     = null
  nullable    = true
}

variable "provisioner_marketplace_image" {
  description = "OPTIONAL: Azure Marketplace image specification for the provisioner VM."
  type = list(object({
    publisher = string
    offer     = string
    sku       = string
    version   = string
  }))
  default  = null
  nullable = true
}

variable "provisioner_vm_type" {
  description = "OPTIONAL: Azure VM size for the provisioner instance (used during deploy operations). Defaults to the provider's built-in default."
  type        = string
  default     = null
  nullable    = true
}

variable "provisioning_timeout_minutes" {
  description = "OPTIONAL, DEPRECATED: ignored by provider 1.4.15 and later, which bound create, scale, and replacement only by the operation timeouts (provider_timeout_minutes and the per-operation provider_*_timeout_minutes overrides) plus cluster_stall_window for cluster-side stalls. Still passed through for configuration compatibility; setting it on 1.4.15+ produces a deprecation warning at every plan, so leave it null. Remove it from configurations and size provider_timeout_minutes for the platform's worst case instead (it must cover any time new VMs spend held by platform automation or pre_run hooks)."
  type        = number
  default     = null
  nullable    = true

  validation {
    condition     = var.provisioning_timeout_minutes == null || (var.provisioning_timeout_minutes >= 5 && var.provisioning_timeout_minutes <= 240)
    error_message = "provisioning_timeout_minutes must be between 5 and 240 (the provider's accepted range), or null for the provider default of 30."
  }
}

variable "resource_group_name" {
  description = "Name of this deployment's Azure resource group, used exactly as given. The provider creates the group if it does not exist. Alternatively, pre-create the group -- and resources for the deployment such as the Key Vault (see key_vault_id) -- when RBAC grants or policy exemptions must be in place before the first apply. Do not share the group with any other VMs. On Qumulo Core versions below 7.10.1 that is a hard requirement: the floating-IP reconciler on those versions strips secondary IPs from every NIC in the group it does not recognize, so a shared group loses addresses to the cluster. A plan-time warning reports this whenever the version to be installed -- explicit cluster_version or auto-selected latest -- is below 7.10.1. Versions 7.10.1 and later touch only addresses the cluster owns."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-zA-Z0-9._()-]{1,90}$", var.resource_group_name)) && !endswith(var.resource_group_name, ".")
    error_message = "resource_group_name must be a valid Azure resource group name: 1-90 characters of letters, digits, periods, underscores, hyphens, or parentheses, not ending in a period."
  }
}

variable "soft_capacity_limit_tb" {
  description = "OPTIONAL: Soft capacity limit in TB (50 to 10000). Default is 500TB. Can be increased to add storage, but cannot be decreased. It's like a quota, unused capacity is not billed."
  type        = number
  default     = 500
  nullable    = false
}

variable "ssh_public_key_id" {
  description = "REQUIRED unless the legacy ssh_public_key_path is set: Resource ID of the Azure SSH key (Microsoft.Compute/sshPublicKeys) whose public key is installed on the cluster nodes, e.g. \"/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/sshPublicKeys/<name>\". This is the preferred way to supply the key. Create one with az sshkey create, generating a new key pair or uploading an existing public key; the private key stays with you. Must be in azure_subscription_id. Exactly one of this and ssh_public_key_path must be set."
  type        = string
  default     = null
  nullable    = true
  validation {
    condition     = var.ssh_public_key_id == null || can(regex("^/subscriptions/[0-9a-fA-F-]+/resourceGroups/[^/]+/providers/Microsoft\\.Compute/sshPublicKeys/[^/]+$", var.ssh_public_key_id))
    error_message = "ssh_public_key_id must be the resource ID of an Azure SSH key: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/sshPublicKeys/<name>."
  }
  validation {
    condition     = var.ssh_public_key_id == null || startswith(lower(var.ssh_public_key_id), lower("/subscriptions/${var.azure_subscription_id}/"))
    error_message = "ssh_public_key_id must be in azure_subscription_id; the azurerm provider reads it from that subscription."
  }
  validation {
    condition     = (var.ssh_public_key_id != null) != (var.ssh_public_key_path != null)
    error_message = "Set exactly one of ssh_public_key_id or ssh_public_key_path: the cluster nodes need an SSH public key."
  }
}

variable "ssh_public_key_path" {
  description = "LEGACY: Path to a local SSH public key file for SSH access to cluster nodes, e.g. \"~/.ssh/id_rsa.pub\", kept for configurations written before ssh_public_key_id existed. Prefer ssh_public_key_id; exactly one of the two must be set. The file's contents are read on the host running Terraform and passed to the provider; \"~\" is expanded to the home directory. Do not set this to the key content itself."
  type        = string
  default     = null
  nullable    = true
  validation {
    condition     = var.ssh_public_key_path == null || fileexists(pathexpand(var.ssh_public_key_path))
    error_message = "ssh_public_key_path must name a file that exists on the host running Terraform (\"~\" is expanded). The file's contents are sent to the provider; do not set this to the key itself."
  }
}

variable "storage_class" {
  description = "OPTIONAL: Storage backing the cluster's persistent data. HOT supports STANDARD and INTELLIGENT_TIERING. Defaults to the provider's built-in default for the chosen cluster_product_type."
  type        = string
  default     = null
  nullable    = true
}

variable "storage_encryption_identity_id" {
  description = "OPTIONAL: Resource ID of the user-assigned managed identity that the cluster's storage accounts use to reach the key in key_vault_key_id. Required with that key, and set only with it. It cannot be added or changed after the first apply. tools/least-privilege makes the identity and prints its ID. See the README."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.storage_encryption_identity_id == null || can(regex("(?i)^/subscriptions/[0-9a-f-]+/resourceGroups/[^/]+/providers/Microsoft\\.ManagedIdentity/userAssignedIdentities/[^/]+$", var.storage_encryption_identity_id))
    error_message = "storage_encryption_identity_id must be a user-assigned managed identity resource ID: /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<name>."
  }
}

variable "storage_replication_type" {
  description = "OPTIONAL: Azure storage replication type (immutable after creation). LRS or ZRS."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.storage_replication_type == null || contains(["LRS", "ZRS"], var.storage_replication_type)
    error_message = "storage_replication_type must be null, \"LRS\", or \"ZRS\"."
  }
}

variable "subnet_id" {
  description = "Full Azure resource ID of the subnet. The cluster's storage accounts are restricted to this subnet. The subnet must have the Microsoft.KeyVault and Microsoft.Storage service endpoints enabled."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^/subscriptions/[0-9a-fA-F-]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+/subnets/[^/]+$", var.subnet_id))
    error_message = "subnet_id must be a full Azure subnet resource ID of the form /subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Network/virtualNetworks/<vnet>/subnets/<subnet>."
  }
}

variable "tags" {
  description = "OPTIONAL: Tags to apply to all Azure resources created for this cluster."
  type        = map(string)
  default     = null
  nullable    = true
}

variable "vm_type" {
  description = "Azure VM size for cluster nodes. Only L-series storage-optimized VMs are supported (e.g. Standard_L8s_v4)."
  type        = string
  nullable    = false
}
