# Least-privilege roles and identities for CNQ Azure deployments

Standalone Terraform that creates the minimum Azure roles and identities a CNQ
deployment needs. Run it once as a privileged administrator (creating role
definitions and assignments requires Owner or User Access Administrator on the
scopes involved). The deployment itself then runs under the narrow grants
created here instead of Owner or Contributor + User Access Administrator.

This configuration is independent of the wrapper: it has its own state, and its
outputs feed the wrapper's inputs.

## What it creates

| Object | Scope | Held by |
|---|---|---|
| Resource group (optional) | -- | the deployment |
| Custom role `Qumulo CNQ Deployer` | deployment resource group | deployer principal |
| Custom role `Qumulo CNQ Deployer Subscription` | subscription (reads + soft-delete purge) | deployer principal |
| Custom role `Qumulo CNQ Deployer Network` | cluster virtual network | deployer principal |
| Custom role `Qumulo CNQ Deployer Storage` (optional) | persistent-storage resource group | deployer principal |
| Custom role `Qumulo CNQ Deployer Capacity Reservation` (optional) | capacity reservation group | deployer principal |
| Custom role `Qumulo CNQ Deployer Encryption Key` (optional) | vault of the encryption key | deployer principal |
| Custom role `Qumulo CNQ Deployer Encryption` (adopted clusters only) | deployment resource group | deployer principal |
| Custom role `Qumulo CNQ Subnet Join` | cluster virtual network | node identity |
| Custom role `Qumulo CNQ Cluster Node` | deployment resource group | node identity |
| Custom role `Qumulo CNQ Operator` (when there are operators) | deployment resource group | operators |
| User-assigned identity `<rg>-node` (or [yours](#using-identities-you-already-have)) + grants | resource group | cluster node VMs |
| User-assigned identity `<rg>-provisioner` (or yours) + grants | resource group | provisioner VM |
| User-assigned identity `<rg>-deployer` (optional) | resource group | terraform runner VM |
| User-assigned identity `<rg>-storage-encryption` + grant on the key's vault (optional) | resource group | storage accounts |
| Disk encryption set `<rg>-disk-encryption` + grants on the key's vault (optional) | resource group | node and provisioner disks |

The node and provisioner identity outputs plug into the wrapper's
`cluster_node_identity_id` and `provisioner_identity_id`. Supplying both makes
the qumulo provider skip all of its own role management: no subscription-scope
subnet-join custom role, no built-in-role assignments to VM identities, and no
permission preflight. The `wrapper_tfvars` output lists exactly what to set.

## Who holds what

Three principals take part in a deployment, but the wrapper's `terraform.tfvars`
names only two of them. The third, the deployer, is whoever runs `terraform`, so
it is never a tfvars value.

### Roles to principals

| Custom role | Scope | Held by | Appears in wrapper tfvars as |
|---|---|---|---|
| `Qumulo CNQ Deployer` | deployment resource group | deployer | -- (it is the principal running terraform) |
| `Qumulo CNQ Deployer Subscription` | subscription | deployer | -- |
| `Qumulo CNQ Deployer Network` | cluster virtual network | deployer | -- |
| `Qumulo CNQ Deployer Storage` (only with `persistent_storage_resource_group`) | persistent-storage resource group | deployer | -- |
| `Qumulo CNQ Deployer Capacity Reservation` (only with `capacity_reservation_group_id`) | capacity reservation group | deployer | -- |
| `Qumulo CNQ Deployer Encryption Key` (only with `key_vault_key_id`) | vault of the encryption key | deployer | -- |
| `Qumulo CNQ Deployer Encryption` (only with `adopted_encryption`) | deployment resource group | deployer | -- |
| `Qumulo CNQ Cluster Node` | deployment resource group | node identity `<rg>-node` | `cluster_node_identity_id` |
| `Qumulo CNQ Subnet Join` | cluster virtual network | node identity `<rg>-node` | `cluster_node_identity_id` |
| `Qumulo CNQ Operator` (when there are operators) | deployment resource group | each operator | -- (people, not tfvars) |

The `Deployer` roles (the optional ones only when their setting is used)
belong together on the one principal that runs `terraform`. None of
them goes on the node or provisioner identity.

Built-in roles complete each identity:

| Identity | Built-in roles (deployment resource group unless noted) | Wrapper tfvars |
|---|---|---|
| node `<rg>-node` | Key Vault Secrets User (or a Get/List access policy on an access-policy vault); Storage Blob Data Reader (on the persistent-storage resource group when that is set) | `cluster_node_identity_id` |
| provisioner `<rg>-provisioner` | App Configuration Data Owner; Reader; Key Vault Secrets User (or a Get/List access policy) | `provisioner_identity_id` |
| storage `<rg>-storage-encryption` (only with `key_vault_key_id`) | Key Vault Crypto Service Encryption User, on the key's vault | `storage_encryption_identity_id` |
| the disk encryption set's own identity (only with `key_vault_key_id`) | Key Vault Crypto Service Encryption User and Reader, on the key's vault | `disk_encryption_set_id` (the set) |

The provisioner has no custom role; it needs only those built-ins.

The `wrapper_tfvars` output prints the IDs. Copy the node and provisioner ones into the wrapper:

```hcl
cluster_node_identity_id = "<output cluster_node_identity_id>"   # <rg>-node
provisioner_identity_id  = "<output provisioner_identity_id>"    # <rg>-provisioner
```

Set both. With only one set, the provider's roles for the other identity are
missing, or need rights the narrow deployer does not have.

### What ends up attached to each VM

| VM | Identity attached | Who attaches it |
|---|---|---|
| Terraform runner | deployer `<rg>-deployer` (the `deployer_identity` output), or none if you deploy as a person or service principal through `deployer_principal_id` | you, once, before the first apply. Then pin it: `ARM_CLIENT_ID` + `ARM_USE_MSI=true` for azurerm, `AZURE_CLIENT_ID` for the qumulo provider. See the runner hint in [PERMISSIONS.md](PERMISSIONS.md). |
| Provisioner VM (transient, one per create, update, scale or replace) | provisioner `<rg>-provisioner` | the provider, from `provisioner_identity_id` |
| Cluster node VMs | node `<rg>-node` | the provider, from `cluster_node_identity_id`, on create, scale-up and replacement alike |

Do not attach anything by hand to the provisioner or node VMs.

Do not attach the node or provisioner identity to the runner. The deployer
attaches them to the VMs it builds; the `assign/action` right for that is in the
`Qumulo CNQ Deployer` role. The runner needs only the deployer identity, and the
cluster VMs never need the deployer identity.

Humans watching a deploy (`operator_principal_ids`, and the person who ran this
module) get read-only access at the deployment resource group: Reader, App
Configuration Data Reader, Log Analytics Reader and the `Qumulo CNQ Operator`
custom role (boot-diagnostics serial logs). They are not attached to any VM.

## Using identities you already have

Set `cluster_node_identity_id`, `provisioner_identity_id` or both in the
wrapper's `terraform.tfvars` before you apply this module. It then gives those
identities the roles above and creates none in their place. The output returns
the IDs in use. With one of them set, it creates the other: copy that ID into
the wrapper's file too.

- One identity can serve as both.
- The identity can be in another resource group or subscription. Whoever applies
  this module then needs to read it and to assign roles on it, because the
  deployer gets Managed Identity Operator there. The deployer needs that to
  attach the identity to the VMs.
- Pasting in the IDs this module created changes nothing. It recognizes them by
  their name (`<rg>-node` or `<rg>-provisioner`) and resource group. If you made
  an identity with that name there yourself, the apply stops with "already
  exists"; import it the same way as a role below.
- For a cluster converted from azure-terraform-cnq, also set
  `create_resource_group = false`: its resource group exists. Never set that for
  a group this module created, since the module would then delete it.

### Roles the identity already holds

Azure allows a role only once per principal and scope. If your identity already
holds one that this module grants at the same scope, for example from the setup
guide of the legacy azure-terraform-cnq module, the apply stops with
`RoleAssignmentExists`. It removes nothing of yours, and you can import the role
and apply again. Take the ID from the `az role assignment list` command below:
the ID in the error message has no hyphens, so an import doesn't accept it. To
avoid the stop, look before the first apply. Print the
identity's principal ID, then its roles at each scope in the table:

```
az identity show --ids <identity ID> --query principalId -o tsv
az role assignment list --scope <scope ID> \
  --query "[?principalId=='<principal ID>'].[roleDefinitionName, id]" -o tsv
```

| Role | Scope | `to` |
|---|---|---|
| Key Vault Secrets User | `key_vault_id` if set, else the resource group | node: `azurerm_role_assignment.node_key_vault_secrets[0]`; a separate provisioner identity: `azurerm_role_assignment.provisioner_key_vault_secrets[0]` |
| Storage Blob Data Reader (node) | `persistent_storage_resource_group` if set, else the resource group | `azurerm_role_assignment.node_blob_reader` |
| App Configuration Data Owner (provisioner) | the resource group | `azurerm_role_assignment.provisioner_appconfig_data_owner` |
| Reader (provisioner) | the resource group | `azurerm_role_assignment.provisioner_reader` |
| Key Vault Administrator (`deployer_principal_id`) | `key_vault_id` | `azurerm_role_assignment.deployer_customer_key_vault[0]` |

For each role it prints at that scope, add a block to a new file `imports.tf` in
this directory. Leave out a role held only at another scope: importing that one
would replace it. The upgrade script always sets `key_vault_id`, so there a Key
Vault Secrets User on the resource group is left out. This is the full set for
one identity in both roles, with neither `key_vault_id` nor
`persistent_storage_resource_group` set:

```hcl
import {
  to = azurerm_role_assignment.node_key_vault_secrets[0]
  id = "<ID printed for Key Vault Secrets User>"
}
import {
  to = azurerm_role_assignment.node_blob_reader
  id = "<ID printed for Storage Blob Data Reader>"
}
import {
  to = azurerm_role_assignment.provisioner_appconfig_data_owner
  id = "<ID printed for App Configuration Data Owner>"
}
import {
  to = azurerm_role_assignment.provisioner_reader
  id = "<ID printed for Reader>"
}
```

Then plan. It must import as many as you listed, and must not replace or destroy
any of them. The cluster keeps these roles throughout. Delete `imports.tf` after the
apply. From then on the roles belong to this module, so destroying it removes
them.

- **If you applied this module before with its own identities,** first run
  `terraform state rm` on the same addresses. They still hold the grants of the
  old identities, and Terraform doesn't import into an address in use.
- **Key Vault Administrator** comes from the legacy `persistent-storage` root
  (v1.2.9 and later), which grants it to whoever ran it. After the import, run
  `terraform state rm azurerm_role_assignment.terraform_keyvault_admin` in that
  root, so that only one state owns it.
- The identity's other roles stay as they are. Those from the legacy guide (the
  two custom roles, Key Vault Secrets Officer, App Configuration Reader and
  Virtual Machine Contributor) aren't needed once this module's roles work. Wait
  at least 30 minutes after the apply before you remove any.

## Usage

The shared deployment values -- subscription, subnet, resource group, location,
tags, `key_vault_id`, `key_vault_key_id`, `admin_pwd_or_keyvault_secret_id`, `deletion_protection`,
`persistent_storage_resource_group`, `ns_provision`,
`ns_resource_group_name`, `custom_image_id`
(which also supplies the provisioner's image), `ssh_public_key_id`,
`cluster_node_identity_id`, `provisioner_identity_id`, and the `*_private_dns_zone_id` and
`private_link_*_dns_zone_id` zones -- are
inherited from the wrapper's
top-level `terraform.tfvars`: this module declares the same variable names, so
one file supplies both configurations. Fill in this directory's
`terraform.tfvars` with what the wrapper does not know (the deployer principal
and any extra operators), then run with both files, later file winning:

```
terraform init
terraform apply -var-file=../../terraform.tfvars -var-file=terraform.tfvars
```

Azure can take up to about 30 minutes to honour assignments to custom roles it
has just created. Until then the deployer is refused, so wait before the first
deployment, and check that a `terraform plan` of the deployment, run as the
deployer, completes without authorization errors.

Terraform warns about the wrapper file's variables this module does not declare
("Value for undeclared variable"); the warnings are expected and harmless. To
override an inherited value, set it in this directory's file -- the second
`-var-file` wins.

Then copy the `wrapper_tfvars` output into the wrapper's configuration. By
default the module creates the deployer: a user-assigned managed identity named
`<resource_group_name>-deployer`. Attach it to the terraform runner VM (the
`deployer_identity` output has its IDs) and pin it with `ARM_CLIENT_ID` /
`AZURE_CLIENT_ID` if the VM carries several identities. To deploy as an
existing principal instead -- a person, service principal, or an identity you
already manage -- set `deployer_principal_id`, which overrides the creation.

Finding an object ID with the az CLI:

```
az ad signed-in-user show --query id -o tsv                      # yourself
az ad user show --id person@example.com --query id -o tsv        # another user
az ad sp show --id <appId> --query id -o tsv                     # service principal
az identity show -g <rg> -n <name> --query principalId -o tsv    # managed identity
```

## Encrypting with your own key

With `key_vault_key_id` set, this module makes the cluster's disk encryption set
and storage identity, and gives both access to the key. The deployer can only
read the vault and the key, so it cannot give or take away access to them. The
machine that runs this needs no network access to the vault. The wrapper's
[README](../../README.md#encrypting-with-your-own-key-optional) lists what the
vault and the key must meet.

1. Set `key_vault_key_id` in the wrapper's `terraform.tfvars` and apply this
   module.
2. Copy `disk_encryption_set_id` and `storage_encryption_identity_id` from the
   `wrapper_tfvars` output into the wrapper's `terraform.tfvars`, before the
   first apply of the wrapper.
3. Wait about 10 minutes before that first apply. Azure needs time to honour the
   set's and the identity's access to the key, and nothing checks it: a clean
   `terraform plan` does not show it. If the create fails because Azure refuses
   access to the key, apply again later.

**While the cluster exists, it needs what this module made for the key.** Without
the set, the identity, and their access to the key, the cluster stops and cannot
reach its data. So Terraform refuses, with `Instance cannot be destroyed`, any plan
that deletes or replaces one of them: `terraform destroy`, removing
`key_vault_key_id`, a key in another vault, or setting `adopted_encryption`. A
refused plan changes nothing. The refusal does not cover:

- another key in the same vault, which changes the set in place. Do not change
  `key_vault_key_id` while the cluster exists.
- a `module` block that calls this module. Removing the block removes the refusal
  with it, and the next apply deletes everything.
- changes made outside Terraform, for example in the Portal.

**To destroy this module after the cluster is gone:**

1. Destroy the cluster with the wrapper, and check that nothing else uses the set
   or the identity.
2. In this directory, copy `allow_encryption_destroy.tf.example` to
   `allow_encryption_destroy_override.tf`. That lifts the refusal.
3. Run `terraform destroy`.
4. Delete `allow_encryption_destroy_override.tf`, so that the next cluster is
   protected.

**Clusters adopted from azure-terraform-cnq with their own key.** Leave all three
values null in the wrapper, and set `adopted_encryption = true` in this
directory's `terraform.tfvars`. The provider goes on managing the cluster's disk
encryption set, so this module makes no set, identity, or grants for the key, and
the deployer can change and delete the set. Destroy leaves the set's role
assignments on the vault, because the deployer cannot remove them, and the
provider logs a warning, visible with `TF_LOG=WARN`. Remove them by hand. The
import itself needs one more right; see
[PERMISSIONS.md](PERMISSIONS.md#optional-grants).

## Sharing one set of roles across deployments

By default each run of this module creates its own copy of the custom roles,
named with `name_suffix`. With several clusters, or when a separate team owns
role definitions, create one set with the
[`role-definitions`](role-definitions/) submodule and point each deployment at
it:

```
# Once, by whoever owns role definitions (needs roleDefinitions/write on every
# assignable scope):
cd role-definitions
terraform init
terraform apply -var azure_subscription_id=<sub> -var name_suffix=shared
terraform output -json role_definitions
```

Then, in this directory's `terraform.tfvars`:

```
role_definitions = {
  deployer              = "<id from the output>"
  deployer_subscription = "<id>"
  deployer_network      = "<id>"
  subnet_join           = "<id>"
  cluster_node          = "<id>"
  deployer_storage      = "<id>"   # when persistent_storage_resource_group is set
  operator              = "<id>"   # when there are operators (the default)
  # deployer_capacity_reservation when capacity_reservation_group_id is set;
  # deployer_encryption_key when key_vault_key_id is set;
  # deployer_encryption instead of it when adopted_encryption is true
}
```

This module then creates only the identities and role assignments. The plan
fails if a role is missing or does not grant an action this deployment needs.
Create the set with the same `include_soft_delete_purge` setting your
deployments use.

The submodule's definition IDs are derived from the subscription, role and
`name_suffix`, so they are known in advance. A platform team can name them in a
role-assignment condition that lets application teams assign only these roles.

**Changing the roles later:**
- Re-apply the shared set to change it in place for every deployment at once.
- Or stage a new version: apply the submodule again with a new `name_suffix`
  (for example in a second module block), **wait at least 30 minutes**, then
  point deployments at it one at a time, and remove the old set when nothing
  uses it. Azure refuses to delete a role that is still assigned. Moving to a
  set that Azure already honours creates each new assignment before deleting
  the old one, so running clusters keep their floating-IP rights and the
  deployer keeps its rights.
- Moving too soon after a set is created leaves the deployer and the cluster
  node identity without working rights for up to about 30 minutes: the old
  assignments are gone and Azure is not yet honouring the new ones. Removing
  `role_definitions` to go back to this module's own roles always does this,
  because it creates the roles in the same apply. Do it when no deployment
  needs Terraform for the next 30 minutes and no node is likely to fail over.
- The submodule's `fingerprint` output changes exactly when the rights change.

Custom roles that carry data actions cannot be assignable at a management
group, so `assignable_scopes` takes subscriptions and resource groups only.

## Upgrading

New provider and wrapper releases sometimes need new grants. Before you
upgrade, check [CHANGELOG.md](CHANGELOG.md) for the release you are moving to,
then re-apply this module (or edit the roles in the Portal) first.

## Operators: watching and troubleshooting a deployment

The deployment principal is deliberately narrow, so the humans running a
deploy cannot see its progress with their own accounts. The identity that runs
this Terraform gets read-only operator access automatically (disable with
`grant_executor_operator_access = false`, e.g. for a pipeline principal); list
any additional operators' object IDs in `operator_principal_ids`. Each
operator gets, at the deployment resource group: Reader (see the resources),
App Configuration Data Reader (the provisioner's status keys, e.g.
`az appconfig kv show --endpoint
https://<deployment>-deployment.azconfig.io --auth-mode login --key
last-run-status`), Log Analytics Reader (the provisioner log via
`tools/get-provisioner-log.sh`), and the `Qumulo CNQ Operator` custom role
(the VMs' boot-diagnostics serial logs, which `tools/hooks/watch-hooks.sh`
reads and Reader does not cover). Deploy as the locked-down principal; watch
and troubleshoot as yourself. The App Configuration grant matters even for
administrators: the status keys are a data-plane read, which no management
role -- Owner included -- carries.

## Why each grant exists

Every right, its consumer, and an Azure Portal walkthrough for creating the
same setup by hand live in [PERMISSIONS.md](PERMISSIONS.md). The grants were
derived from what the qumulo provider, the wrapper, and Qumulo Core actually
call -- not from prior documentation -- and verified by live deployments
(create, scale, replace, destroy) running under exactly these permissions.

## Out of scope: provider-managed identities

Deploying without `cluster_node_identity_id` and `provisioner_identity_id`
makes the provider create system-assigned identities and assign roles itself,
including a per-deployment custom role at subscription scope. That path
requires the deployer to hold `Microsoft.Authorization/roleDefinitions` and
`roleAssignments` write at subscription scope -- it is role administration by
the deployment, not a least-privilege model, and this module does not support
it. Always pass both identity outputs to the wrapper.

## Key Vault grants

Two vaults can come from outside the deployment, and both are read at plan
time to pick the grant form their permission model needs:

- `key_vault_id` (customer-managed cluster vault): RBAC model -- the deployer
  gets Key Vault Administrator on the vault, the node and provisioner
  identities Key Vault Secrets User on it. Access-policy model -- the deployer
  gets Reader on the vault plus an access policy (secrets Get/List/Set/Delete,
  storage Get/List/Set/Delete/GetSAS/ListSAS/SetSAS/DeleteSAS), the node and
  provisioner identities a secrets Get/List policy.
- The vault holding `admin_pwd_or_keyvault_secret_id` when that is a secret
  reference: the deployer gets Key Vault Secrets User on the secret (RBAC) or a
  secrets Get policy (access policies). The resource-ID form of the reference
  names the vault; for the URI form set `admin_password_key_vault_id`.

Both vaults must be in the deployment's subscription (the azurerm provider
here is configured for that subscription only).

## Known limits

- Scale-up, node replacement, and destroy run under the same grants; destroy
  of the resource group itself is not granted (this module owns the group).
- The optional threat-detection feature is not covered; it additionally needs
  the AAD SSH extension and a dedicated vault.
- NeuralSearch (`ns_provision`) lives in its own resource group,
  `ns_resource_group_name` or by default `<resource_group_name>-search`. This
  module creates that group and gives the deployer the same role there. For a
  group that already exists set `create_ns_resource_group = false`; left null,
  it follows `create_resource_group`. Apply this module before the wrapper
  apply that turns `ns_provision` on. The provider leaves the group in place on
  destroy.
- Custom role names are tenant-unique; `name_suffix` (default: the resource
  group name) keeps parallel deployments from colliding.
- **Node VMs must keep exactly one managed identity**, the node identity. Qumulo Core asks Azure for tokens without naming an
  identity, so if anything adds a second one (Azure Policy that installs
  monitoring agents often does), Core uses the wrong identity or none.
  Floating IPs stop attaching or moving. A node that reboots, upgrades or is
  replaced cannot read its storage keys from Key Vault, so the cluster cannot
  form quorum until the extra identity is removed. Only the node logs show it
  ([provider issue 1166](https://github.com/Qumulo/terraform-provider-qumulo-cloud/issues/1166),
  second VM identity breaks BYO node identity). Until that is fixed, exempt
  the deployment resource group from policies that add identities to VMs, or
  remove an added identity before any restart or upgrade.
