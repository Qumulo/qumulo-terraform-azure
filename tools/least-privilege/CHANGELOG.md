# Least-privilege module change log

This module ships inside the wrapper, so entries are listed by wrapper
release. Each entry says which grants changed, why, and what you have to do
when you upgrade.

## Upgrading

- **Terraform users:** re-run this module with both var files, as in the
  README. Role definitions keep their names and update in place, so existing
  assignments stay as they are. New optional assignments appear only when you
  set their variable.
- **Portal users:** edit each custom role listed in the entry (**Access
  control (IAM) → Roles →** the role **→ Edit → JSON**) and add the new
  actions. [PERMISSIONS.md](PERMISSIONS.md) always holds the current full JSON.
- Azure can take a few minutes to apply a changed role. Apply the module
  before you upgrade the wrapper or provider that needs the new grants.

## Unreleased

Brings the grants in line with qumulo provider 1.4.38.

**Added: Qumulo CNQ Deployer** (deployment resource group)
- `Microsoft.Compute/proximityPlacementGroups/read` and `/delete`. Since
  provider 1.4.32, destroy and failed-create rollback look for a legacy
  placement group on every cluster. Without read, the provider logs a
  misleading warning that a placement group "was left in place". Delete is
  used only for clusters adopted from azure-terraform-cnq.
- `Microsoft.Compute/diskEncryptionSets/read`. Destroy, rollback and tag
  updates look up the cluster's disk encryption set. Without it they log a
  warning.
- `Microsoft.Authorization/locks/read` is now granted even with
  `deletion_protection` off. Refresh and destroy read locks either way.
  Without it they log warnings.
- Data actions `Microsoft.KeyVault/vaults/secrets/recover/action`,
  `/update/action` and `/delete`. Without recover, a provisioner run fails when
  it rewrites a soft-deleted secret. Update disables old secret versions;
  delete removes the legacy admin-password secret.

**Added: Qumulo CNQ Deployer Storage** (persistent-storage resource group,
only when `persistent_storage_resource_group` is set)
- `Microsoft.Network/networkInterfaces/read`, `privateEndpoints/read`,
  `/write`, `/delete`, and `privateEndpoints/privateDnsZoneGroups/read`,
  `/write`, `/delete`. **Without these, destroy fails**: it lists and deletes
  private endpoints in this group on every cluster, even when none were
  enabled.
- `Microsoft.Authorization/locks/read`, always.
- The same three Key Vault secret data actions as the Deployer role.

**Added: Qumulo CNQ Deployer Capacity Reservation** (new, optional)
- Created when `capacity_reservation_group_id` is set (inherited from the
  wrapper, which added it in this release). It grants
  `Microsoft.Compute/capacityReservationGroups/read` and `/deploy/action` on
  the group. Without it, node VM creation fails.

**Changed: customer Key Vault with access policies**
- The deployer's secret permissions add `Recover`.

## v1.4.5

- Removed `provisioner_custom_image_id`. `custom_image_id` now also supplies
  the provisioner's image, and the image Reader grant follows it. Delete the
  old variable from your tfvars.

## v1.4.3

- First release of the module. It creates:
  - the Deployer, Deployer Subscription, Deployer Network, Deployer Storage,
    Cluster Node and Subnet Join roles
  - the node, provisioner and deployer identities
  - grants for private-endpoint approval, custom images, and the customer
    and admin-password vaults
