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
| Custom role `Qumulo CNQ Subnet Join` | cluster virtual network | node identity |
| Custom role `Qumulo CNQ Cluster Node` | deployment resource group | node identity |
| User-assigned identity `<rg>-node` + grants | resource group | cluster node VMs |
| User-assigned identity `<rg>-provisioner` + grants | resource group | provisioner VM |
| User-assigned identity `<rg>-deployer` (optional) | resource group | terraform runner VM |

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
| `Qumulo CNQ Cluster Node` | deployment resource group | node identity `<rg>-node` | `cluster_node_identity_id` |
| `Qumulo CNQ Subnet Join` | cluster virtual network | node identity `<rg>-node` | `cluster_node_identity_id` |

The `Deployer` roles (four of them, or five with a capacity reservation
group) belong together on the one principal that runs `terraform`. None of
them goes on the node or provisioner identity.

Built-in roles complete each identity:

| Identity | Built-in roles (deployment resource group unless noted) | Wrapper tfvars |
|---|---|---|
| node `<rg>-node` | Key Vault Secrets User (or a Get/List access policy on an access-policy vault); Storage Blob Data Reader (on the persistent-storage resource group when that is set) | `cluster_node_identity_id` |
| provisioner `<rg>-provisioner` | App Configuration Data Owner; Reader; Key Vault Secrets User (or a Get/List access policy) | `provisioner_identity_id` |

The provisioner has no custom role; it needs only those built-ins.

The `wrapper_tfvars` output prints the two identity IDs. Copy them into the wrapper:

```hcl
cluster_node_identity_id = "<output cluster_node_identity_id>"   # <rg>-node
provisioner_identity_id  = "<output provisioner_identity_id>"    # <rg>-provisioner
```

Set both, or neither. With only one set, the provider still manages roles for
the other identity, which the narrow deployer cannot do.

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
Configuration Data Reader and Log Analytics Reader. They are not attached to any
VM.

## Usage

The shared deployment values -- subscription, subnet, resource group, location,
tags, `key_vault_id`, `admin_pwd_or_keyvault_secret_id`, `deletion_protection`,
`persistent_storage_resource_group`, `custom_image_id`
(which also supplies the provisioner's image), and the `*_private_dns_zone_id` zones -- are
inherited from the wrapper's
top-level `terraform.tfvars`: this module declares the same variable names, so
one file supplies both configurations. Fill in this directory's
`terraform.tfvars` with what the wrapper does not know (the deployer principal
and any extra operators), then run with both files, later file winning:

```
terraform init
terraform apply -var-file=../../terraform.tfvars -var-file=terraform.tfvars
```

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
  (for example in a second module block), point deployments at it one at a
  time, and remove the old set when nothing uses it. Azure refuses to delete a
  role that is still assigned. Moving the node identity to the new set creates
  its new assignments before deleting the old ones, so running clusters keep
  their floating-IP rights.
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
last-run-status`), and Log Analytics Reader (the provisioner log via
`tools/get-provisioner-log.sh`). Deploy as the locked-down principal; watch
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

- Provider releases through 1.4.13 have a defect in the pre-created-identity
  path ([provider #790](https://github.com/Qumulo/terraform-provider-qumulo-cloud/issues/790),
  fix in [#795](https://github.com/Qumulo/terraform-provider-qumulo-cloud/pull/795)):
  the provisioner logs in with the wrong identity and every operation fails.
  Until a release carries the fix, pass the SAME identity for both
  `cluster_node_identity_id` and `provisioner_identity_id` and give it the
  union of both identities' grants.
- Destroy on current provider releases fails at its final step trying to
  delete a role this deployment mode never creates
  ([provider #791](https://github.com/Qumulo/terraform-provider-qumulo-cloud/issues/791));
  all deployment resources are removed first. Do not simply re-run destroy
  ([provider #792](https://github.com/Qumulo/terraform-provider-qumulo-cloud/issues/792));
  verify the resource group is empty, then remove the resource from state.
- Scale-up, node replacement, and destroy run under the same grants; destroy
  of the resource group itself is not granted (this module owns the group).
- The optional search appliance and threat-detection features are not covered;
  they additionally need `Microsoft.Compute/virtualMachines/runCommand/action`
  and, for threat detection, AAD SSH extension and a dedicated vault.
- Custom role names are tenant-unique; `name_suffix` (default: the resource
  group name) keeps parallel deployments from colliding.
