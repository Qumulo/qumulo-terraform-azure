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

**Added: Azure SSH key support** (wrapper `ssh_public_key_id`)
- Qumulo CNQ Deployer gains `Microsoft.Compute/sshPublicKeys/read`.
- When `ssh_public_key_id` is set, the deployer also gets Reader on that SSH
  key resource, wherever it lives. The wrapper reads the key at plan time, and
  without the grant the plan fails before anything is created.
- New variable `ssh_public_key_id`, inherited from the wrapper's tfvars, and
  added to the `wrapper_tfvars` output.

Upgrade: set `ssh_public_key_id` in the wrapper's `terraform.tfvars`, then
re-apply this module before the wrapper plan that switches to the key
resource. Do the same before each later rotation to a different SSH key
resource: the deployer can read only the key this module last granted.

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
