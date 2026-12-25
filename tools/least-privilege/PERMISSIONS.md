# CNQ least-privilege permissions: Azure Portal walkthrough

This document builds the same roles, identities, and assignments as the
Terraform in this directory, one step at a time in the Azure Portal, and
explains why each right exists as you add it. Use it when your RBAC team works
in the Portal, when grants need change-review one at a time, or as the
reference for what the Terraform creates and why.

Every permission below was derived from what the qumulo provider, the wrapper,
and Qumulo Core actually call, and verified by live deployments running under
exactly these grants -- create, scale, node replacement, and destroy.

## What you will create

| Object | Scope | Held by |
|---|---|---|
| Resource group | -- | the deployment |
| Managed identity `<rg>-node` | lives in the resource group | cluster node VMs |
| Managed identity `<rg>-provisioner` | lives in the resource group | provisioner VM |
| Custom role `Qumulo CNQ Deployer` | deployment resource group | deployer principal |
| Custom role `Qumulo CNQ Deployer Subscription` | subscription | deployer principal |
| Custom role `Qumulo CNQ Deployer Network` | virtual network | deployer principal |
| Custom role `Qumulo CNQ Cluster Node` | deployment resource group | node identity |
| Custom role `Qumulo CNQ Subnet Join` | virtual network | node identity |
| Custom role `Qumulo CNQ Operator` | deployment resource group | operators (step 8) |
| Built-in role assignments | see step 7 | node + provisioner identities, operators |

The deployer principal is whatever runs `terraform` -- a user, a service
principal, or the managed identity of a runner VM. (The Terraform in this
directory creates a `<rg>-deployer` managed identity for that purpose by
default; in the Portal, decide up front which principal deploys.)

**Several deployments?** The custom roles above can be created once and shared
by every deployment, instead of once per deployment: see "Sharing one set of
roles across deployments" in the [README](README.md). In the Portal, that means
creating each custom role once, with the subscription as its assignable scope,
and skipping steps 3-6 (and the custom role in step 8) for later
deployments.

## Before you start

You need rights to create resource groups, managed identities, custom roles,
and role assignments at the scopes involved -- in practice, Owner or
Contributor + User Access Administrator on the subscription. This is the
one-time privileged step; nothing after it runs privileged.

Have on hand: the subscription ID, a name for the deployment resource group,
the resource ID of the cluster subnet, and the object ID of the deployer
principal. Object IDs come from the az CLI: `az ad signed-in-user show --query
id -o tsv` (yourself), `az ad user show --id person@example.com --query id -o
tsv` (another user), `az ad sp show --id <appId> --query id -o tsv` (a service
principal), or `az identity show -g <rg> -n <name> --query principalId -o tsv`
(a managed identity).

## Step 1: Create the deployment resource group

Portal: **Resource groups → Create.** Pick the region the cluster will deploy
into.

Why pre-created: the deployer's role is scoped to this group, so the group
must exist before the role can be defined on it -- and a pre-created group is
also where your organization can attach RBAC grants and policy exemptions
before the first `terraform apply`. Keep the group dedicated to one
deployment.

## Step 2: Create the managed identities

Portal: **Managed Identities → Create**, twice, in the deployment resource
group: one for the cluster nodes (e.g. `<rg>-node`) and one for the
provisioner (e.g. `<rg>-provisioner`).

Why they exist: supplying pre-created identities to the wrapper
(`cluster_node_identity_id`, `provisioner_identity_id`) makes the provider
skip all of its own role administration -- without them, it assigns broad
built-in roles (Virtual Machine Contributor, Network Contributor) to
system-assigned identities and creates a custom role at subscription scope,
which requires the deployer to hold `Microsoft.Authorization` write at the
subscription. Pre-creating the identities is what makes a least-privilege
deployer possible.

- The **node identity** is the cluster's runtime identity: Qumulo Core uses it
  to manage floating IPs and to read secrets and storage.
- The **provisioner identity** belongs to the short-lived VM that configures
  the cluster and reports progress.

Identities you already have work too, wherever they live, and one identity can
serve as both. Give it every node and provisioner role in step 7, each once. If
it is outside the deployment resource group, also assign **Managed Identity
Operator** (built-in) on the identity to the deployer: attaching it to a VM needs
`Microsoft.ManagedIdentity/userAssignedIdentities/assign/action` there, and the
Deployer role reaches only the deployment resource group.

## Step 3: Custom role "Qumulo CNQ Deployer" (resource group)

Portal: the resource group → **Access control (IAM) → Add → Add custom role →
JSON tab**, paste, then Review + create. Replace `<subscription-id>` and
`<resource-group>`.

```json
{
  "properties": {
    "roleName": "Qumulo CNQ Deployer (<resource-group>)",
    "description": "Minimum resource-group permissions to deploy and operate a CNQ cluster.",
    "assignableScopes": [
      "/subscriptions/<subscription-id>/resourceGroups/<resource-group>"
    ],
    "permissions": [
      {
        "actions": [
          "Microsoft.Resources/subscriptions/resourceGroups/read",
          "Microsoft.Resources/subscriptions/resourceGroups/write",
          "Microsoft.Compute/virtualMachines/read",
          "Microsoft.Compute/sshPublicKeys/read",
          "Microsoft.Compute/virtualMachines/write",
          "Microsoft.Compute/virtualMachines/delete",
          "Microsoft.Compute/virtualMachines/extensions/write",
          "Microsoft.Compute/virtualMachines/extensions/read",
          "Microsoft.Compute/virtualMachines/runCommand/action",
          "Microsoft.Compute/virtualMachines/deallocate/action",
          "Microsoft.Compute/virtualMachines/start/action",
          "Microsoft.Compute/virtualMachines/instanceView/read",
          "Microsoft.Compute/disks/read",
          "Microsoft.Compute/disks/write",
          "Microsoft.Compute/disks/delete",
          "Microsoft.Compute/proximityPlacementGroups/read",
          "Microsoft.Compute/proximityPlacementGroups/delete",
          "Microsoft.Compute/diskEncryptionSets/read",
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
          "Microsoft.Authorization/locks/read",
          "Microsoft.Authorization/locks/write",
          "Microsoft.Authorization/locks/delete"
        ],
        "notActions": [],
        "dataActions": [
          "Microsoft.KeyVault/vaults/secrets/getSecret/action",
          "Microsoft.KeyVault/vaults/secrets/setSecret/action",
          "Microsoft.KeyVault/vaults/secrets/readMetadata/action",
          "Microsoft.KeyVault/vaults/secrets/recover/action",
          "Microsoft.KeyVault/vaults/secrets/update/action",
          "Microsoft.KeyVault/vaults/secrets/delete",
          "Microsoft.KeyVault/vaults/storageaccounts/read",
          "Microsoft.KeyVault/vaults/storageaccounts/set/action",
          "Microsoft.KeyVault/vaults/storageaccounts/delete",
          "Microsoft.KeyVault/vaults/storageaccounts/sas/read",
          "Microsoft.KeyVault/vaults/storageaccounts/sas/set/action",
          "Microsoft.KeyVault/vaults/storageaccounts/sas/delete"
        ],
        "notDataActions": []
      }
    ]
  }
}
```

Why each block:

- **Resource group read/write.** The provider reads the group on every
  operation and writes it to update deployment tags. Delete is deliberately
  absent: this model pre-creates the group, and the provider only deletes
  groups it created itself.
- **Virtual machines, disks, extensions.** The cluster nodes and the
  provisioner VM, their OS and data disks, and the Azure Monitor agent
  extension the provider installs on the provisioner for log streaming.
- **Proximity placement group read/delete, disk encryption set read.** Destroy
  and the automatic rollback after a failed create look for a proximity
  placement group left by clusters adopted from the older azure-terraform-cnq
  module, and delete it when they find one (provider 1.4.32 and later). They
  also look up a disk encryption set of the cluster's own. Both checks run for
  every cluster. Without read, Azure answers 403 before it answers "not found",
  and the provider logs a warning that a placement group "was left in place" even
  though none ever existed. Delete is used only when the group exists. A cluster
  with the wrapper's `disk_encryption_set_id` skips the second check. Its create
  and every later change read the set in that ID instead.
- **Boot-diagnostics read.** The wrapper's apply-side hook watch
  (`tools/hooks/apply-hook-watch.sh` / `.ps1`) runs as the deployer and reads
  each deployment VM's boot-diagnostics serial log to show hook progress
  during `terraform apply`. That read is
  `virtualMachines/retrieveBootDiagnosticsData/action`; without it every read
  is refused (`AuthorizationFailed`) and the watch streams no hook lines. It
  also lists the deployment resource group each poll
  (`subscriptions/resourceGroups/resources/read`) to tell a growing create
  from a rollback. The deployment still succeeds.
- **NICs, NSGs, ASGs, public IPs, and their join actions.** The provider
  creates these directly. In Azure, creating a resource that *references*
  another requires a join action on the referenced resource: a NIC that sits
  behind a network security group needs `networkSecurityGroups/join/action`, an
  IP configuration that joins an application security group needs
  `applicationSecurityGroups/joinIpConfiguration/action`, and so on. Public IP
  rights cover deployments with public endpoints.
- **Private endpoints and DNS zone groups.** Created when private-endpoint
  options are enabled. Creating a private endpoint also auto-approves its
  connection on the target service, and Azure checks that as a linked
  authorization on the target: without
  `PrivateEndpointConnectionsApproval/action` on the storage account, vault, or
  App Configuration store, the endpoint PUT fails with
  `LinkedAuthorizationFailed` even though `privateEndpoints/write` is granted.
- **Storage accounts, containers, listKeys.** The cluster's object storage.
  `listKeys` exists because the provider signs SAS definitions with an account
  key and stores them in Key Vault for the cluster's data path; the key itself
  never leaves the deployment flow.
- **Key Vault and App Configuration (management plane).** The provider creates
  a vault for cluster secrets and an App Configuration store for provisioning
  status. The `keyValues` actions are how it reads and writes status entries
  through ARM: `keyValues/action` is Azure's read operation for that API --
  there is no `keyValues/read` management action.
- **Managed identity read/write/assign.** `assign/action` attaches the
  pre-created identities to the VMs; `read` resolves their client IDs; `write`
  lets the provider keep identity tags in step with deployment tags.
- **Role assignments (read/write/delete) and permissions/read.** The one
  Authorization grant that cannot be dropped: on every create, the provider
  grants the terraform principal App Configuration Data Reader on the store it
  just created, and fails the deployment if that grant fails. The store does
  not exist before the deployment, so the assignment cannot be pre-created.
  Scoped to this resource group only. `permissions/read` serves the provider's
  own permission pre-check.
- **Log Analytics and data collection.** The provisioner streams its log to a
  Log Analytics workspace through a data collection endpoint and rule.
  `workspaces/sharedKeys/action` looks out of place but is required: Azure
  validates it when a data collection rule is created against the workspace,
  and without it the provider silently skips log streaming and the deployment
  produces no provisioner log. `workspaces/query/read` and
  `workspaces/query/*/read` are read-only: they let
  `tools/get-provisioner-log.sh` / `.ps1`, run as the deployer (for example
  on the runner), query the provisioner log table `QumuloProvisioner_CL`.
  Without them that query is refused (`Forbidden`); operators can still read
  the log with their own grants (step 8).
- **Data actions (Key Vault data plane).** The provider creates the vault with
  RBAC authorization and immediately uses the data plane as the terraform
  principal: it stores the cluster admin password and per-storage-account SAS
  definitions (the `storageaccounts`/`sas` entries are the vault's managed
  storage account API). The wrapper also reads the admin password back when
  it is supplied as a Key Vault reference. The delete entries cover cleanup
  of SAS definitions at destroy. `secrets/recover/action` lets the provider
  restore a soft-deleted secret it writes again (without it, that provisioner
  run fails); `secrets/update/action` disables old secret versions after each
  provisioner run; `secrets/delete` removes the legacy admin-password secret.
- **Locks.** Management locks live under `Microsoft.Authorization`, which
  Contributor does not carry. All three are needed whether or not the
  wrapper's `deletion_protection` is on: refresh reads the deletion-protection
  state; the wrapper switches protection on and off in place, so that apply
  needs `/write` and `/delete`; and the provider deletes its
  `qumulo-deletion-protection` lock before deleting each VM and storage account,
  protected or not. This lets the deployer remove any lock in the group; use an
  Azure Policy or a lock at a higher scope for locks it must not remove.
- **VM extensions.** The provider installs a monitoring agent on the
  provisioner VM and polls the install, which needs `extensions/read` as well
  as `/write` (without it you get a warning and no log-streaming confirmation).
- **Run Command.** The provider follows the NeuralSearch appliance's first boot
  by running a command on its VM. `runCommand/action` runs commands as root on
  any VM in the group, cluster nodes included; `extensions/write`, which every
  deployment needs, already allows as much.
- **Deallocate, start, instance view.** A change of the wrapper's `ns_vm_type`
  resizes the NeuralSearch appliance in place: the provider stops its VM,
  changes the size, and starts it again.

## Step 4: Custom role "Qumulo CNQ Deployer Subscription" (subscription)

Portal: the subscription → **Access control (IAM) → Add → Add custom role →
JSON tab**.

```json
{
  "properties": {
    "roleName": "Qumulo CNQ Deployer Subscription (<resource-group>)",
    "description": "Subscription-level reads and soft-delete purges for CNQ deployment.",
    "assignableScopes": ["/subscriptions/<subscription-id>"],
    "permissions": [
      {
        "actions": [
          "Microsoft.Resources/subscriptions/read",
          "Microsoft.Resources/subscriptions/resources/read",
          "Microsoft.Compute/skus/read",
          "Microsoft.KeyVault/deletedVaults/read",
          "Microsoft.KeyVault/locations/deletedVaults/read",
          "Microsoft.KeyVault/locations/deletedVaults/purge/action",
          "Microsoft.AppConfiguration/locations/deletedConfigurationStores/read",
          "Microsoft.AppConfiguration/locations/deletedConfigurationStores/purge/action"
        ],
        "notActions": [],
        "dataActions": [],
        "notDataActions": []
      }
    ]
  }
}
```

Why: these operations have no resource-group scope. The subscription read
serves tenant discovery when the provider's clients start; `resources/read`
lets the wrapper find a Key Vault by name when the admin password is supplied
as a vault URI; `skus/read` validates the requested VM size. The four
soft-delete entries let the provider purge a soft-deleted vault or App
Configuration store when a deployment is recreated under the same name --
without them, a redeploy after destroy stalls on name collisions until the
purge is done by hand. If your policy forbids purge rights, omit those four
entries and plan on manual purges.

## Step 5: Custom roles at the virtual network

Portal: the virtual network → **Access control (IAM) → Add → Add custom role →
JSON tab**, twice.

```json
{
  "properties": {
    "roleName": "Qumulo CNQ Deployer Network (<resource-group>)",
    "description": "Read and join the CNQ cluster's subnet; link private DNS zones to its VNet.",
    "assignableScopes": ["<virtual-network-resource-id>"],
    "permissions": [
      {
        "actions": [
          "Microsoft.Network/virtualNetworks/join/action",
          "Microsoft.Network/virtualNetworks/subnets/read",
          "Microsoft.Network/virtualNetworks/subnets/join/action",
          "Microsoft.Network/virtualNetworks/checkIpAddressAvailability/read"
        ],
        "notActions": [],
        "dataActions": [],
        "notDataActions": []
      }
    ]
  }
}
```

Why: the wrapper reads the subnet to validate its service endpoints; creating
NICs inside the subnet requires `subnets/join/action`; linking privatelink DNS
zones to the VNet requires `virtualNetworks/join/action`. The
`checkIpAddressAvailability/read` entry deserves a note: floating-IP
allocation probes candidate addresses with the CheckIPAddressAvailability API,
and when the caller lacks this right, Azure returns an empty **200** response
rather than a 403 -- the provider reads that as "no free addresses in the
subnet," a misleading failure that looks like subnet exhaustion. Grant it and
the probe returns real availability.

```json
{
  "properties": {
    "roleName": "Qumulo CNQ Subnet Join (<resource-group>)",
    "description": "Join the CNQ cluster's subnet.",
    "assignableScopes": ["<virtual-network-resource-id>"],
    "permissions": [
      {
        "actions": ["Microsoft.Network/virtualNetworks/subnets/join/action"],
        "notActions": [],
        "dataActions": [],
        "notDataActions": []
      }
    ]
  }
}
```

Why a second, one-action role: the node identity attaches floating IPs as
secondary IP configurations in the cluster subnet at runtime, and that is the
only network right it needs at the VNet. Keeping it separate from the
deployer's network role keeps the runtime identity's grant as small as it can
be.

## Step 6: Custom role "Qumulo CNQ Cluster Node" (resource group)

Portal: the deployment resource group → **IAM → Add custom role → JSON tab**.

```json
{
  "properties": {
    "roleName": "Qumulo CNQ Cluster Node (<resource-group>)",
    "description": "Qumulo Core's floating-IP management on cluster node NICs.",
    "assignableScopes": [
      "/subscriptions/<subscription-id>/resourceGroups/<resource-group>"
    ],
    "permissions": [
      {
        "actions": [
          "Microsoft.Network/networkInterfaces/read",
          "Microsoft.Network/networkInterfaces/write",
          "Microsoft.Network/applicationSecurityGroups/joinIpConfiguration/action",
          "Microsoft.Network/networkSecurityGroups/join/action"
        ],
        "notActions": [],
        "dataActions": [],
        "notDataActions": []
      }
    ]
  }
}
```

Why: Qumulo Core's floating-IP reconciler runs on the cluster under the node
identity. It lists the resource group's NICs and rewrites node NIC IP
configurations; because those configurations reference the NIC's application
security groups and network security group, the two join actions are required
for the write to be accepted. These four actions replace the Virtual Machine
Contributor and Network Contributor grants the provider would otherwise assign
-- a large reduction for the identity that runs on the cluster itself.

## Step 7: Role assignments

The assignments are grouped by scope, because in the Portal you open each scope
once and add all of its assignments there.

At each scope: **Access control (IAM) → Add → Add role assignment**. Pick the
role, then choose members:
- for the node and provisioner identities: **Members → Managed identity**
- for the deployer: **User, group, or service principal**, or **Managed
  identity** if the deployer is the `<resource-group>-deployer` identity

Each assignment is one role to one member, so a scope with several rows means
repeating Add role assignment once per row.

### At the deployment resource group (7 assignments)

| Role | Assign to | Why |
|---|---|---|
| Qumulo CNQ Deployer | deployer | everything in step 3. **Set the "What user can do" condition; see [below](#the-what-user-can-do-condition-on-the-qumulo-cnq-deployer-assignment).** |
| Qumulo CNQ Cluster Node | node identity | floating-IP management |
| Key Vault Secrets User (built-in) | node identity | Qumulo Core reads the SAS definitions the provider stored in the vault |
| Storage Blob Data Reader (built-in) | node identity | reads deployment assets from blob storage. With `persistent_storage_resource_group`, assign it on that resource group instead (see [Optional grants](#optional-grants)). |
| App Configuration Data Owner (built-in) | provisioner identity | writes the provisioning status keys that the provider and operators poll |
| Reader (built-in) | provisioner identity | resolves the resources it reports against |
| Key Vault Secrets User (built-in) | provisioner identity | matches the grant the provider makes for its own provisioner identities |

The built-in grants use resource-group scope because the vault, storage
accounts, and App Configuration store do not exist until the first deploy, so
they cannot be granted per-resource in advance.

### At the cluster's virtual network (2 assignments)

| Role | Assign to | Why |
|---|---|---|
| Qumulo CNQ Deployer Network | deployer | subnet read/join, DNS links, IP availability |
| Qumulo CNQ Subnet Join | node identity | floating IPs join the subnet |

### At the subscription (1 assignment)

| Role | Assign to | Why |
|---|---|---|
| Qumulo CNQ Deployer Subscription | deployer | everything in step 4 |

Some configurations add assignments at other scopes: a persistent-storage
resource group, a customer Key Vault, private DNS zones, an image gallery, a
capacity reservation group, or the state storage account. Those are listed under
[Optional grants](#optional-grants), each with the scope it goes on.

### The "What user can do" condition on the Qumulo CNQ Deployer assignment

When you assign **Qumulo CNQ Deployer**, the Portal adds a **Conditions** tab
and asks **What user can do**. It asks because the role carries
`Microsoft.Authorization/roleAssignments/write` and `/delete`, and Azure treats
any role that can create role assignments as privileged. Constrain it. (The
Terraform in this directory sets this condition for you; turn it off with
`constrain_deployer_role_assignments = false` only if the deployer must grant
other roles.)

**What the deployer actually assigns.** With both `cluster_node_identity_id`
and `provisioner_identity_id` set, as in this document, the provider creates
exactly one role assignment:

- **App Configuration Data Reader**, to the deployer itself, on the App
  Configuration store each create makes. The provider polls deployment status
  through it. The store does not exist before the deployment, so this
  assignment cannot be made in advance.

The provider skips its other grants on this path:

- The provisioner grants (App Configuration Data Owner, and the per-run Key
  Vault secret read) are made only for a system-assigned provisioner identity.
- The node storage grants are skipped because the roles are pre-configured.
- Its role-assignment cleanup covers only the system-assigned identities it
  created itself.

**Portal steps** (in the Add role assignment flow for Qumulo CNQ Deployer):

1. On **Conditions**, under **What user can do**, choose **Allow user to only
   assign selected roles to selected principals (fewer privileges)**.
2. Click **Select roles and principals**.
3. **Roles:** add only **App Configuration Data Reader**.
4. **Principals:** add only the **deployer principal itself**. That is the
   `<resource-group>-deployer` managed identity, or the user or service
   principal that runs terraform.
5. Apply the same constraint to the **remove** action, so the deployer can
   remove only that role from itself.
6. Save the condition, then **Review + assign**.

**The same condition as an expression,** for the CLI (`az role assignment
create --condition ... --condition-version 2.0`) or Terraform (`condition` and
`condition_version = "2.0"` on `azurerm_role_assignment`):

```
(
 (
  !(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})
 )
 OR
 (
  @Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {516239f1-63e1-4d78-a4de-a74fb236a071}
  AND
  @Request[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAnyValues:GuidEquals {<deployer-object-id>}
 )
)
AND
(
 (
  !(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})
 )
 OR
 (
  @Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals {516239f1-63e1-4d78-a4de-a74fb236a071}
  AND
  @Resource[Microsoft.Authorization/roleAssignments:PrincipalId] ForAnyOfAnyValues:GuidEquals {<deployer-object-id>}
 )
)
```

- `516239f1-63e1-4d78-a4de-a74fb236a071` is the built-in App Configuration Data
  Reader role.
- `<deployer-object-id>` is the deployer's **object (principal) ID**, not its
  client ID.

**Caveats:**

- This condition fits only the bring-your-own-identity model in this document.
  Without both identity IDs, the provider assigns several more roles (Virtual
  Machine Contributor, Network Contributor, a subnet-join role, storage roles),
  and the condition would block the deployment.
- If you also deploy `qumulo_threat_detection_azure`, the provider grants Key
  Vault Secrets User to the threat-detection appliance's identity. Add that role
  and that principal to the condition.

## Step 8: Operator (human) read-only access

The deployer principal is deliberately narrow, so the people running a deploy
cannot watch it with their own accounts unless you grant them read access.

First create one more custom role. Portal: the deployment resource group →
**IAM → Add custom role → JSON tab**.

```json
{
  "properties": {
    "roleName": "Qumulo CNQ Operator (<resource-group>)",
    "description": "Read CNQ deployment VMs' boot-diagnostics serial logs, which the built-in Reader role does not include.",
    "assignableScopes": [
      "/subscriptions/<subscription-id>/resourceGroups/<resource-group>"
    ],
    "permissions": [
      {
        "actions": [
          "Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action"
        ],
        "notActions": [],
        "dataActions": [],
        "notDataActions": []
      }
    ]
  }
}
```

Why: `tools/hooks/watch-hooks.sh` / `.ps1` follow hook progress by reading
each deployment VM's boot-diagnostics serial log, and that read is a POST
action that Reader's `*/read` does not cover. Without it every read is refused
(`AuthorizationFailed`) and the watch shows no hook lines. The role holds
nothing else.

Then, for each operator, assign at the deployment resource group:

| Role | What it gives the operator |
|---|---|
| Reader (built-in) | see the deployment's resources |
| App Configuration Data Reader (built-in) | the provisioner's status keys, e.g. `az appconfig kv show --endpoint https://<deployment>-deployment.azconfig.io --auth-mode login --key last-run-status` |
| Log Analytics Reader (built-in) | the provisioner log, via `tools/get-provisioner-log.sh` |
| Qumulo CNQ Operator (custom, above) | the VMs' boot-diagnostics serial logs, via `tools/hooks/watch-hooks.sh` |

Deploy as the locked-down principal; watch and troubleshoot as yourself.

Include the administrator who performs this setup: the status keys are an App
Configuration **data**-plane read, and Azure management rights -- even Owner's
`*` -- carry no data actions, so an admin without App Configuration Data
Reader cannot read them either. (The Terraform in this directory adds its own
executor automatically; in the Portal, add yourself here.)

## Optional grants

- **Customer-managed Key Vault** (`key_vault_id`): the deployer reads the
  vault and stores SAS definitions in it; the nodes and provisioner read
  secrets from it. On a vault with the **RBAC permission model**, assign the
  deployer **Key Vault Administrator** on the vault and scope the node and
  provisioner **Key Vault Secrets User** assignments to the vault instead of
  the resource group. On a vault that uses **access policies**, assign the
  deployer **Reader** on the vault (the management-plane read) and add access
  policies: deployer -- secrets Get/List/Set/Delete/Recover and storage
  Get/List/Set/Delete/GetSAS/ListSAS/SetSAS/DeleteSAS; node and provisioner
  identities -- secrets Get/List.
- **Admin password in Key Vault** (`admin_pwd_or_keyvault_secret_id` as a
  secret reference): the deployer reads that secret at apply time, so grant it
  **Key Vault Secrets User** on the secret (RBAC vault) or a secrets **Get**
  access policy (policy vault) -- on whichever vault holds the password, which
  is often not the deployment's vault. Also assign **Reader** on that vault:
  the wrapper looks the vault up before reading the secret, and plan fails
  without it.
- **Nexus API token in Key Vault** (`nexus_api_token_or_keyvault_secret_id`
  as a secret reference; the provider requires a token): the same grants as the
  admin password, on the vault that holds the token.
- **Separate persistent-storage resource group** (clusters adopted from
  azure-terraform-cnq only; a new cluster's storage accounts and Key Vault are
  always created in the deployment resource group): the adopted cluster's
  storage accounts and Key Vault live there, and storage private endpoints are
  placed there. Create a reduced
  copy of the step 3 role containing just
  `Microsoft.Resources/subscriptions/resourceGroups/read`, the
  `Microsoft.Storage` and `Microsoft.KeyVault` blocks (actions and data
  actions), `Microsoft.ManagedIdentity/userAssignedIdentities/read` and
  `/assign/action`, `Microsoft.Network/networkInterfaces/read`, the
  `Microsoft.Network/privateEndpoints` block (including the DNS zone groups),
  and `Microsoft.Authorization/locks/read`, `/write` and `/delete`, and assign it there. The private
  endpoint rights are needed even if you enable no private endpoints: destroy
  and rollback list and delete endpoints in this group every time, and destroy
  fails without them. Also move the node identity's Storage Blob Data Reader to
  that group.
- **NeuralSearch** (wrapper `ns_provision`): the appliance lives in a resource
  group of its own, the wrapper's `ns_resource_group_name` or by default
  `<resource-group>-search`. Create that group if it does not exist, add it to the
  `assignableScopes` of the step 3 role, and assign the role to the deployer
  there too, with the same condition as on the deployment resource group. The
  deployer cannot create the group itself.
- **Encryption with your own key** (wrapper `key_vault_key_id`): make a disk
  encryption set and an identity for the storage accounts, and give both access
  to the key. The vault must use Azure role-based access control. You need the
  right to assign roles on it; the deployer does not.
  1. **Managed Identities → Create**, in the deployment resource group and the
     cluster's region, for example `<rg>-storage-encryption`.
  2. **Disk Encryption Sets → Create**, in the same group and region, for
     example `<rg>-disk-encryption`. Choose **Encryption at-rest with a
     customer-managed key**, your vault and key, **Auto key rotation** on, and a
     system-assigned identity. Without auto rotation, the disks stay on the key
     version you pick here.
  3. On the **key's vault**, under **Access control (IAM)**, assign:

     | Role | Assign to | Why |
     |---|---|---|
     | Key Vault Crypto Service Encryption User (built-in) | storage identity | the storage accounts reach the key |
     | Key Vault Crypto Service Encryption User (built-in) | disk encryption set | the disks reach the key |
     | Reader (built-in) | disk encryption set | the set reads the vault's settings |
     | custom role with `Microsoft.KeyVault/vaults/read` and `Microsoft.KeyVault/vaults/keys/read` | deployer | the provider checks the vault and the key before it creates anything |

     For the custom role, use the vault's resource group as its assignable scope.
  4. Set `key_vault_key_id`, `disk_encryption_set_id`, and
     `storage_encryption_identity_id` in the wrapper to the three resource IDs.
  5. Wait about 10 minutes before the first apply of the wrapper. Azure needs
     time to honour the set's and the identity's access to the key, and nothing
     checks it: a clean `terraform plan` does not show it. If the create fails
     because Azure refuses access to the key, apply again later.

  The step 3 role already lets the deployer read the set and read and assign the
  identity. If they are in another resource group, give the deployer
  `Microsoft.Compute/diskEncryptionSets/read` on the set, and
  `Microsoft.ManagedIdentity/userAssignedIdentities/read` and `/assign/action`
  on the identity. Don't use a group that another cluster's apply created:
  destroying that cluster deletes the group with everything in it.

  The provider never changes or deletes the set, the identity, or their role
  assignments. Keep them as long as the cluster exists; without them it loses
  access to its data.

  Importing the cluster, for example after its state was lost, finds the vault by
  name. That needs `Microsoft.KeyVault/vaults/read` on the subscription, which
  this setup does not grant; grant it to the deployer for the import. If the
  import cannot find the vault, it leaves all three values empty, and the plan
  then refuses them.
- **A cluster adopted from azure-terraform-cnq with its own key**: skip the steps
  above. The provider goes on managing the cluster's disk encryption set, so the
  deployer needs one more role on the deployment resource group:
  `Microsoft.Compute/diskEncryptionSets` `/read`, `/write`, and `/delete`.
  - The import finds the key's vault by name, which needs
    `Microsoft.KeyVault/vaults/read` on the subscription. This setup does not
    grant that; grant it to the deployer for the import.
  - Destroy deletes the set, but the deployer cannot remove the set's role
    assignments on the vault. The provider logs a warning, visible with
    `TF_LOG=WARN`, and leaves them. Remove them by hand.
- **Capacity reservation group** (wrapper `capacity_reservation_group_id`):
  the provider places every new node VM in the group, which Azure authorizes
  as `Microsoft.Compute/capacityReservationGroups/deploy/action` on the group.
  Create a custom role with `Microsoft.Compute/capacityReservationGroups/read`
  and `/deploy/action`, with the group's resource group as its assignable
  scope (a custom role cannot be assignable at a single resource), and assign
  it to the deployer on the group itself.
- **Custom VM images** (wrapper `custom_image_id`, which also supplies the
  provisioner's image): creating a VM from an image the deployer cannot read fails
  (`LinkedAuthorizationFailed` on `galleries/images/versions/read`), so assign
  the deployer **Reader** on the image -- for a Compute Gallery image, on the
  gallery itself, so a refreshed image definition or version deploys without a
  new grant. The gallery may live in another resource group or subscription;
  the assignment goes wherever the image is.
- **Azure SSH key resource** (wrapper `ssh_public_key_id`): the wrapper reads
  the node public key at plan time, so assign the deployer **Reader** on that
  SSH key, wherever it lives. Before rotating to a different key resource,
  assign Reader on the new key first; the plan fails without it.
- **Private DNS zones** (wrapper `blob_`, `keyvault_`, and
  `appconfig_private_dns_zone_id`, and `private_link_*_dns_zone_id`): assign the
  deployer **Private DNS Zone Contributor** on each zone.
- **AzureAD-authenticated Terraform state**: assign the deployer **Storage
  Blob Data Contributor** on the state storage account.
- **Deletion protection**: add the lock write and delete actions to the step 3
  role (and the persistent-storage role if used), as noted in step 3.

## Wire it into the wrapper

```hcl
resource_group_name      = "<resource-group>"
subnet_id                = "<subnet-resource-id>"
cluster_node_identity_id = "/subscriptions/<subscription-id>/resourceGroups/<resource-group>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<rg>-node"
provisioner_identity_id  = "/subscriptions/<subscription-id>/resourceGroups/<resource-group>/providers/Microsoft.ManagedIdentity/userAssignedIdentities/<rg>-provisioner"
```

Of the principals in this document, only the node and provisioner identities
appear in tfvars, plus the storage identity when you encrypt with your own key.
The `Qumulo CNQ Deployer*` roles stay on the deployer principal, which is whoever
runs terraform. The provider attaches the node identity to every cluster node
VM and the provisioner identity to each provisioner VM, so attach neither by
hand. The runner VM, if any, carries only the deployer identity. The full
mapping table is in [README.md](README.md#who-holds-what).

Run `terraform` as the deployer principal. If the deployer is a managed
identity on a runner VM with several identities, pin it with
`ARM_CLIENT_ID` / `AZURE_CLIENT_ID`.

## Hint: runner VMs with auto-attached managed identities

A common trap when the terraform runner is a VM inside the VNet (usual for
private-endpoint deployments): many organizations attach a user-assigned
managed identity to every VM by policy. The qumulo provider authenticates with
Azure's default credential chain, which tries a managed identity **before**
the Azure CLI login -- so terraform silently runs as the auto-attached
identity, not as the user who ran `az login`, and fails with
`AuthorizationFailed` errors naming a principal nobody recognizes. The azurerm
provider has its own CLI-first chain, so the same apply can even authenticate
as two different principals, one per provider, which makes the errors harder
to read.

Fixes, by intent:

- **Deploy as the logged-in CLI user**: set `AZURE_TOKEN_CREDENTIALS` to
  `AzureCLICredential` (PowerShell:
  `$env:AZURE_TOKEN_CREDENTIALS="AzureCLICredential"`). This restricts the
  default chain to the CLI credential only.
- **Deploy as a specific managed identity on the VM** (the deployer identity
  from this setup): set `AZURE_CLIENT_ID` to that identity's client ID for the
  qumulo provider, and `ARM_CLIENT_ID` (with `ARM_USE_MSI=true`) for azurerm.

Either way, set the variables in the same shell that runs terraform, and keep
both providers pointed at the same principal -- the grants in this document
assume one deployer.
