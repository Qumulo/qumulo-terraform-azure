#Internal: the permissions of every Qumulo CNQ custom role, in one place. Both the least-privilege
#module (which creates per-deployment roles by default) and the role-definitions submodule (shared or
#versioned roles) read them from here, so the two can never drift apart. PERMISSIONS.md explains why
#each right exists. This module creates no resources.

variable "include_soft_delete_purge" {
  description = "Include purge of soft-deleted Key Vaults and App Configuration stores in the subscription-scope role."
  type        = bool
}

locals {
  roles = {
    deployer = {
      name        = "Qumulo CNQ Deployer"
      description = "Minimum resource-group permissions to deploy and operate a CNQ cluster with the qumulo terraform provider and wrapper."

      actions = concat(
        [
          "Microsoft.Resources/subscriptions/resourceGroups/read",
          "Microsoft.Resources/subscriptions/resourceGroups/write",

          "Microsoft.Compute/virtualMachines/read",
          "Microsoft.Compute/sshPublicKeys/read",
          "Microsoft.Compute/virtualMachines/write",
          "Microsoft.Compute/virtualMachines/delete",
          "Microsoft.Compute/virtualMachines/extensions/write",
          #Polling the provisioner's monitoring-agent install (and Threat Detection's SSH extension) reads
          #the extension; without it the provider warns and loses log streaming confirmation.
          "Microsoft.Compute/virtualMachines/extensions/read",
          #The provider follows the NeuralSearch appliance's first boot through Azure Run Command.
          "Microsoft.Compute/virtualMachines/runCommand/action",
          #A change of ns_vm_type stops the appliance, resizes it in place, and starts it again; a
          #retried resize reads the instance view.
          "Microsoft.Compute/virtualMachines/deallocate/action",
          "Microsoft.Compute/virtualMachines/start/action",
          "Microsoft.Compute/virtualMachines/instanceView/read",
          "Microsoft.Compute/disks/read",
          "Microsoft.Compute/disks/write",
          "Microsoft.Compute/disks/delete",
          #Destroy and rollback look for a legacy proximity placement group on every cluster and
          #delete it when found (provider 1.4.32+); without read they log a misleading warning.
          "Microsoft.Compute/proximityPlacementGroups/read",
          "Microsoft.Compute/proximityPlacementGroups/delete",
          #Destroy, rollback, and tag updates look up the cluster's disk encryption set.
          "Microsoft.Compute/diskEncryptionSets/read",
          #The wrapper's apply-side hook watch (tools/hooks/apply-hook-watch.sh/.ps1) reads each
          #deployment VM's boot-diagnostics serial log as the deployer; without it every read is
          #refused and the watch streams no hook lines. It also lists the group's resources each poll
          #to tell a growing create from a rollback.
          "Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action",
          "Microsoft.Resources/subscriptions/resourceGroups/resources/read",

          "Microsoft.Network/networkInterfaces/read",
          "Microsoft.Network/networkInterfaces/write",
          "Microsoft.Network/networkInterfaces/delete",
          "Microsoft.Network/networkInterfaces/join/action",
          "Microsoft.Network/networkSecurityGroups/read",
          "Microsoft.Network/networkSecurityGroups/write",
          "Microsoft.Network/networkSecurityGroups/delete",
          "Microsoft.Network/networkSecurityGroups/join/action",
          "Microsoft.Network/applicationSecurityGroups/read",
          "Microsoft.Network/applicationSecurityGroups/write",
          "Microsoft.Network/applicationSecurityGroups/delete",
          "Microsoft.Network/applicationSecurityGroups/joinIpConfiguration/action",
          "Microsoft.Network/publicIPAddresses/read",
          "Microsoft.Network/publicIPAddresses/write",
          "Microsoft.Network/publicIPAddresses/delete",
          "Microsoft.Network/publicIPAddresses/join/action",

          "Microsoft.Network/privateEndpoints/read",
          "Microsoft.Network/privateEndpoints/write",
          "Microsoft.Network/privateEndpoints/delete",
          "Microsoft.Network/privateEndpoints/privateDnsZoneGroups/read",
          "Microsoft.Network/privateEndpoints/privateDnsZoneGroups/write",
          "Microsoft.Network/privateEndpoints/privateDnsZoneGroups/delete",

          "Microsoft.Storage/storageAccounts/read",
          "Microsoft.Storage/storageAccounts/write",
          "Microsoft.Storage/storageAccounts/delete",
          "Microsoft.Storage/storageAccounts/PrivateEndpointConnectionsApproval/action",
          "Microsoft.Storage/storageAccounts/listKeys/action",
          "Microsoft.Storage/storageAccounts/blobServices/containers/read",
          "Microsoft.Storage/storageAccounts/blobServices/containers/write",
          "Microsoft.Storage/storageAccounts/blobServices/containers/delete",

          "Microsoft.KeyVault/vaults/read",
          "Microsoft.KeyVault/vaults/write",
          "Microsoft.KeyVault/vaults/delete",
          "Microsoft.KeyVault/vaults/PrivateEndpointConnectionsApproval/action",
          "Microsoft.AppConfiguration/configurationStores/read",
          "Microsoft.AppConfiguration/configurationStores/write",
          "Microsoft.AppConfiguration/configurationStores/delete",
          "Microsoft.AppConfiguration/configurationStores/PrivateEndpointConnectionsApproval/action",
          "Microsoft.AppConfiguration/configurationStores/keyValues/action",
          "Microsoft.AppConfiguration/configurationStores/keyValues/write",
          "Microsoft.AppConfiguration/configurationStores/keyValues/delete",

          "Microsoft.ManagedIdentity/userAssignedIdentities/read",
          "Microsoft.ManagedIdentity/userAssignedIdentities/write",
          "Microsoft.ManagedIdentity/userAssignedIdentities/assign/action",

          "Microsoft.Authorization/roleAssignments/read",
          "Microsoft.Authorization/roleAssignments/write",
          "Microsoft.Authorization/roleAssignments/delete",
          "Microsoft.Authorization/permissions/read",

          "Microsoft.OperationalInsights/workspaces/read",
          "Microsoft.OperationalInsights/workspaces/write",
          "Microsoft.OperationalInsights/workspaces/delete",
          "Microsoft.OperationalInsights/workspaces/tables/read",
          "Microsoft.OperationalInsights/workspaces/tables/write",
          "Microsoft.OperationalInsights/workspaces/sharedKeys/action",
          #tools/get-provisioner-log.sh/.ps1 query the provisioner log (QumuloProvisioner_CL) in the
          #deployment's workspace; without these the query is refused (Forbidden). Read-only.
          "Microsoft.OperationalInsights/workspaces/query/read",
          "Microsoft.OperationalInsights/workspaces/query/*/read",
          "Microsoft.Insights/DataCollectionEndpoints/Read",
          "Microsoft.Insights/DataCollectionEndpoints/Write",
          "Microsoft.Insights/DataCollectionEndpoints/Delete",
          "Microsoft.Insights/DataCollectionRules/Read",
          "Microsoft.Insights/DataCollectionRules/Write",
          "Microsoft.Insights/DataCollectionRules/Delete",
          "Microsoft.Insights/DataCollectionRuleAssociations/Read",
          "Microsoft.Insights/DataCollectionRuleAssociations/Write",
          "Microsoft.Insights/DataCollectionRuleAssociations/Delete",

          #Refresh reads deletion protection and destroy checks for locks even when
          #deletion_protection is off.
          "Microsoft.Authorization/locks/read",
          #Always granted: deletion_protection is switched in place, so the apply that turns it on or
          #off needs these rights, and the provider deletes its lock before each VM and storage-account
          #delete whether or not protection is on.
          "Microsoft.Authorization/locks/write",
          "Microsoft.Authorization/locks/delete",
        ],
      )

      data_actions = [
        "Microsoft.KeyVault/vaults/secrets/getSecret/action",
        "Microsoft.KeyVault/vaults/secrets/setSecret/action",
        "Microsoft.KeyVault/vaults/secrets/readMetadata/action",
        #Recover a soft-deleted secret on write, disable old secret versions after each
        #provisioner run, and remove the legacy admin-password secret.
        "Microsoft.KeyVault/vaults/secrets/recover/action",
        "Microsoft.KeyVault/vaults/secrets/update/action",
        "Microsoft.KeyVault/vaults/secrets/delete",
        "Microsoft.KeyVault/vaults/storageaccounts/read",
        "Microsoft.KeyVault/vaults/storageaccounts/set/action",
        "Microsoft.KeyVault/vaults/storageaccounts/delete",
        "Microsoft.KeyVault/vaults/storageaccounts/sas/read",
        "Microsoft.KeyVault/vaults/storageaccounts/sas/set/action",
        "Microsoft.KeyVault/vaults/storageaccounts/sas/delete",
      ]
    }

    deployer_subscription = {
      name        = "Qumulo CNQ Deployer Subscription"
      description = "Subscription-level permissions for CNQ deployment: reads that have no resource-group scope, and soft-delete purges."

      actions = concat(
        [
          "Microsoft.Resources/subscriptions/read",
          "Microsoft.Resources/subscriptions/resources/read",
          "Microsoft.Compute/skus/read",
        ],
        var.include_soft_delete_purge ? [
          "Microsoft.KeyVault/deletedVaults/read",
          "Microsoft.KeyVault/locations/deletedVaults/read",
          "Microsoft.KeyVault/locations/deletedVaults/purge/action",
          "Microsoft.AppConfiguration/locations/deletedConfigurationStores/read",
          "Microsoft.AppConfiguration/locations/deletedConfigurationStores/purge/action",
        ] : [],
      )
      data_actions = []
    }

    deployer_network = {
      name        = "Qumulo CNQ Deployer Network"
      description = "Read and join the CNQ cluster's subnet, and link private DNS zones to its virtual network."

      actions = [
        "Microsoft.Network/virtualNetworks/join/action",
        "Microsoft.Network/virtualNetworks/subnets/read",
        "Microsoft.Network/virtualNetworks/subnets/join/action",
        "Microsoft.Network/virtualNetworks/checkIpAddressAvailability/read",
      ]
      data_actions = []
    }

    subnet_join = {
      name        = "Qumulo CNQ Subnet Join"
      description = "Join the CNQ cluster's subnet."

      actions = [
        "Microsoft.Network/virtualNetworks/subnets/join/action",
      ]
      data_actions = []
    }

    deployer_storage = {
      name        = "Qumulo CNQ Deployer Storage"
      description = "Minimum permissions on the persistent-storage resource group: storage accounts, the Key Vault, and their locks."

      actions = concat(
        [
          "Microsoft.Resources/subscriptions/resourceGroups/read",
          #Storage accounts encrypted with a customer's key use an identity in this group. Every tag
          #change looks for it, with or without a key.
          "Microsoft.ManagedIdentity/userAssignedIdentities/read",
          "Microsoft.ManagedIdentity/userAssignedIdentities/assign/action",
          "Microsoft.Storage/storageAccounts/read",
          "Microsoft.Storage/storageAccounts/write",
          "Microsoft.Storage/storageAccounts/delete",
          "Microsoft.Storage/storageAccounts/PrivateEndpointConnectionsApproval/action",
          "Microsoft.Storage/storageAccounts/listKeys/action",
          "Microsoft.Storage/storageAccounts/blobServices/containers/read",
          "Microsoft.Storage/storageAccounts/blobServices/containers/write",
          "Microsoft.Storage/storageAccounts/blobServices/containers/delete",
          "Microsoft.KeyVault/vaults/read",
          "Microsoft.KeyVault/vaults/write",
          "Microsoft.KeyVault/vaults/delete",
          "Microsoft.KeyVault/vaults/PrivateEndpointConnectionsApproval/action",

          #Storage and Key Vault private endpoints live in this group. Destroy and rollback list
          #and delete them here even when none were enabled, and fail without these rights.
          "Microsoft.Network/networkInterfaces/read",
          "Microsoft.Network/privateEndpoints/read",
          "Microsoft.Network/privateEndpoints/write",
          "Microsoft.Network/privateEndpoints/delete",
          "Microsoft.Network/privateEndpoints/privateDnsZoneGroups/read",
          "Microsoft.Network/privateEndpoints/privateDnsZoneGroups/write",
          "Microsoft.Network/privateEndpoints/privateDnsZoneGroups/delete",

          "Microsoft.Authorization/locks/read",
          #Always granted: deletion_protection is switched in place, so the apply that turns it on or
          #off needs these rights, and the provider deletes its lock before each VM and storage-account
          #delete whether or not protection is on.
          "Microsoft.Authorization/locks/write",
          "Microsoft.Authorization/locks/delete",
        ],
      )

      data_actions = [
        "Microsoft.KeyVault/vaults/secrets/getSecret/action",
        "Microsoft.KeyVault/vaults/secrets/setSecret/action",
        "Microsoft.KeyVault/vaults/secrets/readMetadata/action",
        #Recover a soft-deleted secret on write, disable old secret versions after each
        #provisioner run, and remove the legacy admin-password secret.
        "Microsoft.KeyVault/vaults/secrets/recover/action",
        "Microsoft.KeyVault/vaults/secrets/update/action",
        "Microsoft.KeyVault/vaults/secrets/delete",
        "Microsoft.KeyVault/vaults/storageaccounts/read",
        "Microsoft.KeyVault/vaults/storageaccounts/set/action",
        "Microsoft.KeyVault/vaults/storageaccounts/delete",
        "Microsoft.KeyVault/vaults/storageaccounts/sas/read",
        "Microsoft.KeyVault/vaults/storageaccounts/sas/set/action",
        "Microsoft.KeyVault/vaults/storageaccounts/sas/delete",
      ]
    }

    cluster_node = {
      name        = "Qumulo CNQ Cluster Node"
      description = "Minimum permissions for Qumulo Core's floating-IP management on cluster node NICs."

      actions = [
        "Microsoft.Network/networkInterfaces/read",
        "Microsoft.Network/networkInterfaces/write",
        "Microsoft.Network/applicationSecurityGroups/joinIpConfiguration/action",
        "Microsoft.Network/networkSecurityGroups/join/action",
      ]
      data_actions = []
    }

    operator = {
      name        = "Qumulo CNQ Operator"
      description = "Read CNQ deployment VMs' boot-diagnostics serial logs, which the built-in Reader role does not include."

      actions = [
        #tools/hooks/watch-hooks.sh/.ps1 read each deployment VM's boot-diagnostics serial log;
        #without it every read is refused and the watch shows no hook lines.
        "Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action",
      ]
      data_actions = []
    }

    deployer_capacity_reservation = {
      name        = "Qumulo CNQ Deployer Capacity Reservation"
      description = "Place CNQ node VMs in a capacity reservation group."

      actions = [
        "Microsoft.Compute/capacityReservationGroups/read",
        "Microsoft.Compute/capacityReservationGroups/deploy/action",
      ]
      data_actions = []
    }

    deployer_encryption = {
      name        = "Qumulo CNQ Deployer Encryption"
      description = "Manage the disk encryption set and storage identity of a CNQ cluster encrypted with a customer-managed key."

      actions = [
        "Microsoft.Compute/diskEncryptionSets/read",
        "Microsoft.Compute/diskEncryptionSets/write",
        "Microsoft.Compute/diskEncryptionSets/delete",
        "Microsoft.ManagedIdentity/userAssignedIdentities/read",
        "Microsoft.ManagedIdentity/userAssignedIdentities/write",
        "Microsoft.ManagedIdentity/userAssignedIdentities/delete",
        "Microsoft.ManagedIdentity/userAssignedIdentities/assign/action",
      ]
      data_actions = []
    }

    deployer_encryption_key = {
      name        = "Qumulo CNQ Deployer Encryption Key"
      description = "Check the customer-managed key of a CNQ cluster, and give the cluster's encryption identities access to it."

      actions = [
        "Microsoft.KeyVault/vaults/read",
        "Microsoft.KeyVault/vaults/keys/read",
        "Microsoft.Authorization/roleAssignments/read",
        "Microsoft.Authorization/roleAssignments/write",
        "Microsoft.Authorization/roleAssignments/delete",
      ]
      data_actions = []
    }
  }
}

output "roles" {
  description = "Role key => name (without suffix), description, actions and data_actions."
  value       = local.roles
}
