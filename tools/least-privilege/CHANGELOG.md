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
- Azure can take a few minutes to apply a changed role, and up to about 30
  minutes to honour assignments to a role it has just created. Apply the
  module before you upgrade the wrapper or provider that needs the new grants.

## Unreleased

Brings the grants in line with qumulo provider 1.4.39. Everything below was
checked by a full create, update and destroy of a new cluster as a deployer
holding only these grants, with no refused calls. The persistent-storage,
capacity-reservation and customer-vault grants were not part of that run.

**Added: use identities you already have** (`cluster_node_identity_id`,
`provisioner_identity_id`)
- The module now reads these two from the wrapper's `terraform.tfvars`. It gives
  the identity you name the node or provisioner roles and creates none in its
  place. Before, it ignored them and granted its own.
- If they hold the IDs this module created, or are unset, nothing changes: the
  plan only says that the two identities moved to `[0]`.
- **If they name other identities, the next apply moves the roles to those and
  deletes `<rg>-node` or `<rg>-provisioner`**, which the cluster doesn't use.
  First read "Using identities you already have" in the README: roles your
  identity already holds must be imported.
- An identity outside the deployment resource group also gives the deployer
  Managed Identity Operator on it. No custom role changed.

**Added: Qumulo CNQ Deployer** (deployment resource group)
- `Microsoft.Compute/proximityPlacementGroups/read` and `/delete`. Since
  provider 1.4.32, destroy and failed-create rollback look for a legacy
  placement group on every cluster. Without read, the provider logs a
  misleading warning that a placement group "was left in place". Delete is
  used only for clusters adopted from azure-terraform-cnq.
- `Microsoft.Compute/diskEncryptionSets/read`. Destroy, rollback and tag
  updates look up the cluster's disk encryption set. Without it they log a
  warning. With the wrapper's `disk_encryption_set_id`, create and every later
  change read the set in that ID, and fail without this action.
- `Microsoft.Authorization/locks/read`. Refresh and destroy read locks
  whether or not deletion protection is on. Without it they log warnings.
- `Microsoft.Compute/virtualMachines/extensions/read`. The provider installs
  a monitoring agent on the provisioner VM and polls the install, which reads
  the extension. Without it, the provider logs a warning and carries on
  without confirming log streaming.
- Data actions `Microsoft.KeyVault/vaults/secrets/recover/action`,
  `/update/action` and `/delete`. Without recover, a provisioner run fails when
  it rewrites a soft-deleted secret. Update disables old secret versions;
  delete removes the legacy admin-password secret.

**Added: Qumulo CNQ Deployer, for the wrapper's own tools** (deployment
resource group). These callers are the wrapper's scripts, not the provider;
the deployment succeeds without them. Verified in a least-privilege deploy
on provider 1.5.0 (Windows PowerShell 5.1 and bash).
- `Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action`.
  The apply-side hook watch (`tools/hooks/apply-hook-watch.sh` / `.ps1`) runs
  as the deployer and reads each deployment VM's boot-diagnostics serial log.
  Without it every read is refused (`AuthorizationFailed`) and the watch
  streams no hook lines.
- `Microsoft.Resources/subscriptions/resourceGroups/resources/read`
  (read-only). The same watch lists the deployment resource group's resources
  each poll to tell a growing create from a rollback.
- `Microsoft.OperationalInsights/workspaces/query/read` and
  `workspaces/query/*/read` (read-only). `tools/get-provisioner-log.sh` /
  `.ps1` query the provisioner log table `QumuloProvisioner_CL`; run as the
  deployer, for example on the runner, the query was refused (`Forbidden`).

**Added: Qumulo CNQ Operator** (new custom role, deployment resource group,
assigned to every operator: the identity running this module unless
`grant_executor_operator_access = false`, plus `operator_principal_ids`)
- `Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action`, and
  nothing else. `tools/hooks/watch-hooks.sh` / `.ps1` read each deployment
  VM's boot-diagnostics serial log; the built-in Reader operators already
  hold does not include this action, so without it every read is refused
  (`AuthorizationFailed`) and the watch shows no hook lines.
- Re-running this module adds the role and one assignment per operator with no
  new variable: the identity running the module is an operator by default.
  Portal users create the role from step 8 of PERMISSIONS.md.
- Created only when there are operators. With `role_definitions`, add an
  `operator` key (the role-definitions submodule now creates the role); the
  plan fails without it while there are operators.
- New output `operator_role_definition_id`.

**Changed: operator access** (deployment resource group)
- Operators now hold the Qumulo CNQ Operator role next to Reader, App
  Configuration Data Reader and Log Analytics Reader.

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

**Added: encryption with your own key** (new, optional)
- With `key_vault_key_id` set (inherited from the wrapper, which added it in this
  release), the module makes a storage identity and a disk encryption set in the
  deployment resource group. On the key's vault, it gives both Key Vault Crypto
  Service Encryption User, and the set Reader too. The new outputs
  `disk_encryption_set_id` and `storage_encryption_identity_id` go into the
  wrapper, and `wrapper_tfvars` includes them.
- Terraform refuses to delete or replace the set, the identity, or their access to
  the key, because a running cluster would lose access to its data. To destroy this
  module after the cluster is gone, see **Encrypting with your own key** in the
  README.
- New role Qumulo CNQ Deployer Encryption Key, on the key's vault, with
  `Microsoft.KeyVault/vaults/read` and `/vaults/keys/read`. The provider checks the
  vault and the key before it creates anything. The deployer gets no
  role-assignment rights on the vault.
- New variable `adopted_encryption`, for a cluster adopted from
  azure-terraform-cnq with its own key. The module then makes no identity, set, or
  grants for the key. The deployer gets the new role Qumulo CNQ Deployer
  Encryption, with `Microsoft.Compute/diskEncryptionSets/read`, `/write`, and
  `/delete`, because the provider manages that cluster's set.
- The module now also needs the azapi provider. Run `terraform init` again.
- With shared roles (`role_definitions`), the `role-definitions` set gains the two
  roles. Before you set `key_vault_key_id` or `adopted_encryption`, re-apply the
  set, then add `deployer_encryption_key` or `deployer_encryption`.
- The run described above did not cover these grants.

**Changed: Qumulo CNQ Deployer Storage** (only with
`persistent_storage_resource_group`)
- Adds `Microsoft.ManagedIdentity/userAssignedIdentities/read` and
  `/assign/action`. Without the read, a tag change fails, with or without an
  encryption key.
- With shared roles, re-apply the `role-definitions` set before this module.
- The run described above did not cover these grants.

**Changed: customer Key Vault with access policies**
- The deployer's secret permissions add `Recover`.

**Added: read access the wrapper needs to referenced Key Vaults**
- `Reader` on the vault holding the admin password. The wrapper looks the
  vault up before reading the secret, which needs
  `Microsoft.KeyVault/vaults/read`. **Without it, plan fails.** Not added
  for the customer vault (`key_vault_id`), which already has it.
- New inputs `nexus_api_token_or_keyvault_secret_id` and
  `nexus_key_vault_id`, matching the wrapper's. Provider 1.4.39 requires a
  Nexus API token. When it is kept in Key Vault, the deployer gets
  `Key Vault Secrets User` on the secret (or a `Get` access policy) and
  `Reader` on its vault.

**Changed: lock write and delete are now always granted** (Qumulo CNQ
Deployer and Deployer Storage)
- `Microsoft.Authorization/locks/write` and `/delete` no longer depend on
  `deletion_protection`. The wrapper switches deletion protection in place,
  so the apply that turns it on or off needs these rights; a grant tied to
  the variable would be missing in exactly that apply. The provider also
  deletes its `qumulo-deletion-protection` lock before deleting each VM and
  storage account, protected or not; without `/delete` those calls are
  refused (warnings only).
- **Effect:** the deployer can add and remove any management lock in those
  resource groups, including locks you add yourself. Use an Azure Policy, or
  a lock at a higher scope, if the deployer must not remove one.
- `deletion_protection` is still accepted here, so the shared
  `terraform.tfvars` keeps working, but it no longer changes any grant.

**Changed: the Qumulo CNQ Deployer assignment now carries a condition**
- The Deployer role needs `roleAssignments/write` and `/delete` at the
  deployment resource group, because the provider grants the principal
  running Terraform App Configuration Data Reader. Until now the Terraform
  path set no condition (only the Portal steps in PERMISSIONS.md did), so
  anyone holding a deployer token could assign themselves Owner on the group.
- The module now sets the condition: the deployer can create and delete only
  App Configuration Data Reader assignments, and only for itself.
- **Upgrading from v1.4.5 takes a planned wait of up to 30 minutes.**
  Azure cannot add a condition to an existing assignment, and refuses a
  second assignment of the same role at the same scope. So the first apply
  stops with `RoleAssignmentExists` on `deployer_resource_group` and changes
  nothing. When no deployment needs Terraform for the next 30 minutes,
  remove the old assignment and apply again, with the same var files as
  always:

  ```
  terraform destroy -target=azurerm_role_assignment.deployer_resource_group \
    -var-file=../../terraform.tfvars -var-file=terraform.tfvars
  terraform apply -var-file=../../terraform.tfvars -var-file=terraform.tfvars
  ```

  Azure can take up to about 30 minutes to honour a principal's assignment
  after one at the same scope was deleted (about 25 in testing). Until
  then the deployer is refused in the group. Running clusters are not
  affected; only Terraform runs as the deployer are. Before the next one,
  check that a `terraform plan` of the deployment, run as the deployer,
  completes without authorization errors.
- The same applies whenever the condition changes later, for example when
  you change `deployer_caller_object_ids` or
  `constrain_deployer_role_assignments`.
- **Setups where the deployer must grant other roles fail with the
  condition**, for example `qumulo_threat_detection_azure`, which grants Key
  Vault Secrets User to its appliance identity. Set
  `constrain_deployer_role_assignments = false` for those until the module
  supports them.
- With a group as the deployer (`deployer_principal_type = "Group"`), set
  `deployer_caller_object_ids` to the members that run Terraform. The plan
  refuses to continue without it.

**Added: DNS zones the provider registers endpoints in**
- Private DNS Zone Contributor on `private_link_keyvault_dns_zone_id` and
  `private_link_appconfig_dns_zone_id`, when set. The wrapper's
  `terraform.tfvars` supplies both.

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

**Added: NeuralSearch support** (wrapper `ns_provision`)
- Qumulo CNQ Deployer gains
  `Microsoft.Compute/virtualMachines/runCommand/action`. The provider follows
  the appliance's first boot through Azure Run Command.
- It also gains `Microsoft.Compute/virtualMachines/deallocate/action`,
  `/start/action` and `/instanceView/read`, which an in-place resize
  (`ns_vm_type`) uses. These come from the provider's documentation and source;
  no resize has been run with this role yet.
- New variables `ns_provision` and `ns_resource_group_name`, inherited from the
  wrapper's tfvars, and `create_ns_resource_group`. With `ns_provision` true,
  the module creates the appliance's resource group, by default
  `<resource_group_name>-search`, and assigns the Deployer role there under the
  same condition. Set `create_ns_resource_group = false` for a group that
  already exists; left null, it follows `create_resource_group`.

Upgrade: re-apply this module before the wrapper apply that sets
`ns_provision = true`. With `role_definitions`, create a new role set first.

**Added: shared and versioned role definitions**
- New submodule [`role-definitions`](role-definitions/) creates one set of the
  Qumulo CNQ custom roles to share across deployments, or to stage as a new
  version before an upgrade. Role definition IDs are derived from the
  subscription, role and `name_suffix`, so they are known before apply.
- New input `role_definitions`: give it the submodule's `role_definitions`
  output and this module creates no roles, only identities and assignments.
  The plan fails if a role is missing or lacks an action this deployment
  needs.
- **Nothing changes unless you set `role_definitions`.** Role names, IDs and
  assignments stay as they are; the role definitions gained a `count`, and
  `moved` blocks carry existing state across.
- Moving to another set creates each new assignment before deleting the old
  one, for both the deployer and the cluster node identity. Running clusters
  keep floating-IP rights, and Terraform can keep managing the deployment.
  Deleting an assignment and then recreating it at the same scope left the
  deployer without working rights for about 25 minutes in testing.
- **Wait at least 30 minutes after creating a role set before moving a
  deployment onto it.** Assignments to newly created roles took more than 20
  minutes to work in testing, and the move deletes the old assignments
  straight away. Going back to the module's own roles (removing
  `role_definitions`) creates new roles in the same apply, so it always has
  this gap: do it when no deployment needs Terraform for the next 30 minutes.
- The module, and the submodule, now need Terraform 1.12 or later, the same
  as the wrapper. On 1.11 the plan failed when optional inputs were left empty.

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
