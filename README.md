<!-- BEGIN_TF_DOCS -->

<a target="_blank" href="https://qumulo.com/"><img src="./images/qumulo-scale-anywhere-logo.webp" style="width:150px;height:53px;"></a>

# Deploying Cloud Native Qumulo (CNQ) on Azure with Terraform

This repository contains Terraform which deploys a resource group, storage accounts, managed identities, and a CNQ cluster with 1 or 3+ node VMs, using the [Qumulo Terraform Provider](https://qumulo.github.io/terraform-provider-qumulo-cloud/) (`qumulo_filesystem_azure` resource).

This greatly simplifies Terraform operations versus hand-building the underlying Azure resources: the provider creates the resource group (if needed), managed identities, and Key Vault (if needed), and manages the VM Scale Set / node lifecycle, scaling, and upgrades for you. To learn more about the provider read the [provider docs](https://qumulo.github.io/terraform-provider-qumulo-cloud/).

> This repository was converted from Qumulo's [AWS CNQ Terraform](../qumulo-terraform-aws-main). Because the Azure provider resource handles multi-zone placement, floating IPs, and cluster DNS internally, there is no Azure equivalent of the AWS module's `nlb` and `route53-resolver` submodules -- those concerns are just attributes on `qumulo_filesystem_azure` (`availability_zones`, `floating_ip_count`, `cluster_fqdn`). The `secrets` module is preserved, backed by Azure Key Vault instead of AWS Secrets Manager.

## Prerequisites

- An existing Virtual Network and subnet. The subnet **must** have the `Microsoft.KeyVault` and `Microsoft.Storage` service endpoints enabled -- `main.tf` checks this and fails fast with a clear error if they're missing.
- Azure CLI login, a Service Principal, or a Managed Identity with rights to create resource groups, storage accounts, managed identities, Key Vault, and VMs in the target subscription.

## Configure Terraform backend.tf

This Terraform defaults to store state in Azure Blob Storage. As such the ./backend.tf must be configured with the storage account, resource group, and container you choose to store state in.
Note you can't put variables in the backend.tf config, which is why this note is here. If you call this Terraform as a module the backend.tf will be ignored.

## Getting Started with Cloud Native Qumulo (CNQ)

For the full resource schema, defaults, and examples, see the [Qumulo Terraform Provider documentation](https://qumulo.github.io/terraform-provider-qumulo-cloud/).

> ✅ **Tip:** For help with deployment, configuration, updates, scaling out your cluster, and best practices for high performance, [message us on Slack](https://docs.qumulo.com/contacting-qumulo-care-team.html).

---

### Standard Deployment Example

```hcl
module "cloud_native_qumulo" {
  source = "../"
  # ****************************** QUMULO PROVIDER VARIABLES ********************
  #-----------REQUIRED-------------------
  deployment_name       = "cnq-deploy-01"
  location              = "eastus2"
  resource_group_name   = "rg-qumulo"
  subnet_id             = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-network-rg/providers/Microsoft.Network/virtualNetworks/my-vnet/subnets/my-subnet"
  vm_type               = "Standard_L8s_v4"
  azure_subscription_id = "00000000-0000-0000-0000-000000000000"
  ssh_public_key_id     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.Compute/sshPublicKeys/my-ssh-key"

  #------------OPTIONAL------------------
  allow_cidrs              = null
  availability_zones       = ["1", "2", "3"]
  azure_environment        = "public"
  cluster_node_identity_id = null
  custom_image_id          = null
  key_vault_id             = null
  provisioner_identity_id  = null
  provisioner_vm_type      = null
  tags = {
    owner        = "owner"
    department   = "department"
    purpose      = "purpose"
    long_running = "true"
  }

  # ***** Qumulo Cluster Variables ******
  #-----------REQUIRED-------------------
  admin_pwd_or_keyvault_secret_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/<rg>/providers/Microsoft.KeyVault/vaults/<vault_name>/secrets/<secret_name>"
  cluster_name                    = "CNQ-HOT"
  cluster_product_type            = "HOT"
  node_count                      = 3
  deletion_protection             = true

  #------------OPTIONAL------------------
  cluster_version                       = null
  floating_ip_count                     = 3
  nexus_api_token_or_keyvault_secret_id = null
  provider_timeout_minutes              = 30
  storage_class                         = null
  storage_replication_type              = null
  soft_capacity_limit_tb                = null
}

output "outputs_cloud_native_qumulo" {
  value = module.cloud_native_qumulo
}
```

---

## Moving to a new release

`tools/upgrade` carries your settings from an older release (v1.4.3 or later) into a new one: the variables you set, `backend.tf`, local state, and `tools/least-privilege`. Unpack the new release next to your current checkout, then run this in the new one:

```bash
tools/upgrade/upgrade.sh --from ../<old checkout> --dry-run   # reports, writes nothing
tools/upgrade/upgrade.sh --from ../<old checkout>
```

On Windows, use `tools/upgrade/upgrade.ps1 -From ..\<old checkout>`, which works in the PowerShell 5.1 built into Windows. If you update a git clone instead, use `--in-place` (`-InPlace`).

The scripts change nothing in Azure and never run `init`, `plan`, or `apply`. Run `terraform init` and `terraform plan` yourself, and read the plan before you apply. `upgrade.sh --help` lists every option.

### From the legacy azure-terraform-cnq module

For a cluster built with azure-terraform-cnq v1.0.0 to v1.3.3, point the script at that checkout and give the Qumulo Core version the cluster runs now:

```bash
tools/upgrade/upgrade.sh --from ../<legacy checkout> --core-version <x.y.z>
```

It writes `terraform.tfvars`, then prints these steps with your cluster's import ID. Without the import, a plan proposes a second cluster.

1. In `backend.tf`, give the new checkout an empty state of its own, never the legacy one.
2. Set the Nexus API token, which every command below needs: `nexus_api_token_or_keyvault_secret_id` in `terraform.tfvars`, or `QUMULO_NEXUS_API_TOKEN` in the environment.
3. `terraform init`. If you deploy with `tools/least-privilege`, apply it now (see [Using identities you already have](tools/least-privilege/README.md#using-identities-you-already-have)). The nodes' identity can't change after the import, nor `provisioner_identity_id` once it is set.
4. `terraform import qumulo_filesystem_azure.cluster "<subscription ID>/<resource group>/<deployment unique name>"`
5. Check the cluster's capacity limit (`qq capacity_clamp_get`, or `GET /v1/capacity/clamp`) and set `soft_capacity_limit_tb` to it, in TB (decimal; the cluster may report slightly less than the round number). The first apply records your value without comparing it, and the wrapper can never lower it later. To raise the limit, change the value in a separate apply after this one.
6. `terraform plan`. A normal first plan updates the cluster in place, destroys nothing, and may add `terraform_data` resources for the hook watch. Many settings go from unset to a value. IP addresses show as "known after apply", which by itself does not mean that they change. Stop if it destroys anything, or creates or replaces the cluster. Stop too if it changes `vm_type`, `node_count`, `availability_zones`, or the image: that rebuilds or removes nodes, even though the plan calls it an in-place update.
7. `terraform apply`

Import turns on local authentication (access keys) in the cluster's App Configuration store if it was off. The first apply registers the cluster with Nexus if it isn't registered yet, and can start a provisioner VM. If it does, it first deletes the legacy module's provisioner VM with its disk and network interface, and it creates a Log Analytics workspace, a data collection endpoint, and a data collection rule for the provisioner's log. The plan shows neither, and still says 0 to destroy. The cluster can pause for several seconds near the end of the first apply (about 10 in one test).

Never run `terraform destroy` in the legacy checkout afterwards: its state still lists this cluster's resources, so it would delete them, Key Vault included. Once a plan in the new checkout shows no changes, move the legacy state, and that of `persistent-storage/`, to an archive outside the legacy checkout.

## Following a deployment

While `terraform apply` creates or changes the cluster, the wrapper prints the VMs as they appear, the provisioner's status, and the lines of any hook you wired. It needs the az CLI, logged in. Set `hooks_apply_watch = false` to turn it off.

In CI, also set `TF_LOG_PROVIDER=INFO` on the runner for the provider's own progress lines. If a CI apply failed and the retry does not print the wrapper's lines, add `-replace='terraform_data.hook_watch[0]'`. It reruns only the watch and does not touch the cluster.

## SSH access to cluster nodes

Every node VM has a `qumulo` login, and the provider installs the SSH public key you supply on it. The key is installed only on nodes the provider creates, so set it before the first apply, or before a node replacement, for the key to land on those nodes.

Supply the public key as an Azure SSH key resource (`Microsoft.Compute/sshPublicKeys`), the public key Azure stores for you, through `ssh_public_key_id`. This is the counterpart of `ec2_key_pair` in the AWS wrapper: the cloud holds the public key, and the private key stays wherever you keep it. Azure never stores the private key. The older `ssh_public_key_path`, a public key file on the host running Terraform, remains for configurations that already use it. One of the two is required: a plan with neither is refused, so no node is ever built without a key.

### Using an Azure SSH key

Generate a new key pair, which saves the private key on your machine:

```sh
az sshkey create --name <name> --resource-group <rg>
```

Or register a public key you already have:

```sh
az sshkey create --name <name> --resource-group <rg> --public-key "@~/.ssh/id_rsa.pub"
```

The Azure portal offers both under **SSH keys**. Then point the wrapper at the resource:

```hcl
ssh_public_key_id = "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/sshPublicKeys/<name>"
```

`az sshkey show --name <name> --resource-group <rg> --query id -o tsv` prints the ID. The key must be in `azure_subscription_id`, and the identity running Terraform needs `Microsoft.Compute/sshPublicKeys/read` on it: the Reader role carries it, and `tools/least-privilege` grants the deployer Reader on the key when you pass it the same `ssh_public_key_id`. Terraform reads the key during `plan`, so a missing grant fails the plan before anything is created, with Azure's `AuthorizationFailed` naming the action and the key. If your team keeps private keys in Azure Key Vault, store it there as a secret with `az keyvault secret set --file`; that is also the form Azure Bastion reads for Key Vault logins. Log in with `ssh -i <private key> qumulo@<node-ip>`.

### Changing or rotating the key

The key is written into each node VM's OS profile only when the VM is created. These changes all reach the plan as an in-place update to `qumulo_filesystem_azure`, never a replacement:
- pointing `ssh_public_key_id` at a different key
- replacing the public key stored in the same SSH key resource (Terraform re-reads it at every plan)
- switching between `ssh_public_key_id` and `ssh_public_key_path`

The nodes that already exist keep the old key. Only nodes built afterwards get the new one: scale-out, in-service node replacement, and each provisioner run.

To rotate the key on running nodes, update the configuration and push the new key to each node:

1. Point `ssh_public_key_id` at the new key, or update the public key in the existing SSH key resource, and run `terraform apply`. The apply changes no VMs, but from then on every node built by scale-out or replacement gets the new key.
   If you deploy with `tools/least-privilege`, first re-apply it with `ssh_public_key_id` set to the new key. The deployer can read only the key the module last granted, so without this the wrapper plan fails. Updating the public key inside the same SSH key resource needs no re-apply.
2. Push the new public key to each existing node. Either option works:
   - **Azure CLI.** This uses the VMAccess extension and needs no SSH session:
     ```sh
     az vm user update --resource-group <deployment-rg> --name <node-vm> \
       --username qumulo --ssh-key-value "$(az sshkey show -g <rg> -n <new-key> --query publicKey -o tsv)"
     ```
     This appends the key to `/home/qumulo/.ssh/authorized_keys`; the existing key keeps working. It takes about 30 seconds per node VM, with no reboot. The VMAccess extension stays on the VM afterwards, but the provider ignores it: it adds no plan diff and does not block destroy.
   - **SSH, using the old key.** Append the new public key to `~qumulo/.ssh/authorized_keys` on each node.
3. Check that the new private key logs in to every node: `ssh -i <new private key> qumulo@<node-ip>`.
4. Remove the old public key from `authorized_keys` on each node, by editing the file over SSH. Keep the old private key until this step is done.

Both options are changes on the hosts, outside Terraform. Nothing in the plan records them, so keep the configuration pointing at the key the nodes actually carry.

Replacing the nodes is the alternative when you would rather not touch the VMs directly. Change `node_replacement_when_changed` in the same apply as the key:

```hcl
ssh_public_key_id             = "/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/sshPublicKeys/<new-key>"
node_replacement_when_changed = "2026-12-15-ssh-key-rotation"
```

The provider builds a full set of new nodes, moves cluster membership to them in one step, then deletes the old nodes. The cluster stays in service and keeps its data. It is much heavier, though: it takes as long as a fleet roll and changes node IP addresses, so clients should use floating IPs. If you do neither, a later scale-out leaves the cluster with some nodes on each key.

## Private networking (post-deployment)

The `create_storage_private_endpoint`, `create_keyvault_private_endpoint`, and
`create_appconfig_private_endpoint` flags select, per resource, which services get private
endpoints -- an environment can put storage and Key Vault behind private endpoints while App
Configuration stays public. One `terraform apply` deploys the cluster and takes the selected
services private-ready. The qumulo provider deploys with public network access **on** (so the
deployment never depends on private-name resolution) and creates the selected private endpoints --
one per storage account, one for the Key Vault, one for the App Configuration store -- as its
final step, with no DNS attached, reporting them in the `storage_private_endpoints`,
`keyvault_private_endpoint`, and `appconfig_private_endpoint` outputs. In the same apply, after the cluster completes, the wrapper:

1. Creates A records for the endpoints in your Azure Private DNS zones, when the
   `blob_/keyvault_/appconfig_private_dns_zone_id` variables are set -- the `modules/private-dns`
   module, structured like the AWS wrapper's `route53-resolver`: an optional post-cluster module
   that consumes the cluster's computed outputs. On the external-DNS path
   (e.g. Infoblox), leave the zone variables null and feed the `private_endpoints` output to your
   DNS system instead -- one A record `fqdn -> ip_address` per entry. (The App Configuration
   endpoint is safe to exist during and after deployment: Azure only auto-denies a store's public
   traffic on endpoint creation when its `publicNetworkAccess` property was never set, and the
   provider pins it to `Enabled`, so the store keeps its public path until the explicit lockdown.)
2. Links the zones to the cluster VNet (`manage_dns_zone_vnet_links`, default true) -- strictly
   after their records exist, because a linked privatelink zone is authoritative inside the VNet
   and an empty one turns the endpoint FQDNs into NXDOMAIN for the running cluster.
3. With `disable_public_network_access_post_deploy = true`, disables public network access on the storage accounts, the Key Vault (skipped for a
   customer-managed `key_vault_id` vault), and the App Configuration store -- the last step of the
   same apply, performed by the `modules/network-lockdown` module. That module boundary is
   deliberate: today its internals PATCH via the azapi provider; when the qumulo provider
   ships its planned network-lockdown resource, only the module internals change and the azapi
   dependency goes away. (`modules/private-dns` has the same property: if the provider later
   writes zone records itself via zone groups, that module is what shrinks or goes away.) Lockdown is only offered on the Azure DNS path (variable validation enforces the
   zone IDs): the wrapper closes public paths only when the same apply created and linked their
   private replacements. On the external-DNS path, **you own lockdown**: once your DNS serves the
   published records, disable public access from your own tooling -- every `private_endpoints`
   entry carries the `target_resource_id` to PATCH (`publicNetworkAccess = "Disabled"` on the
   storage accounts, Key Vault, and App Configuration store). There is deliberately no settle
   delay between the links and the lockdown: the cluster resolves names on every connection with
   no cache of its own, the node OS resolver holds the displaced public answers for at most 60
   seconds (their measured TTLs), and a connection that races the cutover fails against the closed
   public path and is retried -- the same transient-failure handling object-backed clusters rely
   on for normal cloud-storage weather. Expect up to a minute of retried-connection noise in node
   logs during the cutover, and nothing more.

> ⚠️ **Pre-linked zones:** the safe order above requires the wrapper to own the zone links. If a
> privatelink zone is **already** linked to the cluster VNet (a shared hub zone, or a second
> cluster in the same VNet), set `manage_dns_zone_vnet_links = false` -- and know that this
> deployment's endpoint FQDNs resolve NXDOMAIN inside the VNet from the moment the endpoints are
> created (mid-deployment) until the records land, which can fail the deployment itself. Prefer
> zones that are not yet linked to this VNet. The external-DNS path is unaffected.

> ⚠️ **After lockdown:** run applies that add capacity from a network that resolves and reaches
> the private endpoints -- a scale-up writes SAS definitions to the Key Vault data plane.
> To re-open public access later (e.g. before removing the private networking), note that
> `az storage account update` fails on intelligent-storage accounts (its full-resource PUT
> round-trips `accessTier: Smart`, which Azure rejects on write) -- use a raw PATCH instead:
> `az rest --method patch --url "https://management.azure.com<account-id>?api-version=2024-01-01"
> --body '{"properties":{"publicNetworkAccess":"Enabled"}}'`. `az keyvault update
> --public-network-access Enabled` and `az appconfig update --enable-public-network true` work
> as-is.
> **Destroy needs no special access and no re-enabling:** every resource destroy goes through the
> Azure control plane, which the lockdown does not affect. The lockdown resources deliberately
> perform no API call on destroy, so a wrapper destroy never re-opens public access either.
> During teardown the DNS records and links are removed before the cluster, so still-running
> nodes log storage-resolution errors for the final minutes -- harmless, everything is being
> deleted. One exception: with a customer-managed `key_vault_id` vault, the provider cleans up
> SAS material over that vault's data plane, so the runner must be able to reach the customer's
> own vault.

The subnet's Microsoft.Storage and Microsoft.KeyVault service endpoints stay required in every
mode: a private endpoint changes nothing about traffic until DNS points at it, so deployment and
scale-up traffic ride the service-endpoint path until the records exist.

When your own platform automation, not this wrapper, adds private endpoints and DNS records to the
deployment's services after the provider creates them and then disables public access, wire
`hooks/wait-for-private-endpoints.sh` as the provisioner pre_run hook: it holds cluster create until
the names of the services you list at its top (storage and Key Vault by default) resolve to private
addresses. Do not list services
whose endpoints the `create_*_private_endpoint` flags create -- those endpoints only appear after
the cluster, so the hook would wait until the create timeout. See `hooks/readme.md`.

Capacity scale-ups on the Azure DNS path extend everything in one apply: the provider adds
accounts and (last) their endpoints, the wrapper adds their records and, if lockdown is on, locks
the new accounts down. On the external-DNS path, a scale-up refreshes
the `private_endpoints` output; publish the new entries to your DNS, then lock the new account
down from your own tooling -- the new account stays reachable through the subnet's service
endpoint until you do.

### Zones the provider registers

For the Key Vault and the App Configuration store, the provider can register the endpoint in your
private DNS zone itself, instead of the wrapper writing the record after the cluster deploys:

```hcl
create_keyvault_private_endpoint  = true
private_link_keyvault_dns_zone_id = "/subscriptions/<sub>/resourceGroups/<dns-rg>/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
```

- The zone must already be linked to the cluster VNet.
- Per service, set either `private_link_*_dns_zone_id` or the wrapper's `*_private_dns_zone_id`,
  not both.
- `disable_keyvault_public_network_access` and `disable_appconfig_public_network_access` close
  public access while the cluster is being created. They need the matching zone, and changing them
  on an existing cluster changes nothing in Azure.
- With `disable_keyvault_public_network_access = true`, run Terraform from a network that resolves
  and reaches the Key Vault's private endpoint, for the create and for later applies that add capacity.
- `disable_appconfig_public_network_access = true` has not been tested with a cluster create, and may
  fail: the provider reads the store through Azure Resource Manager, which Azure blocks for a store
  without public access. Leave it unset unless you have tested it.
- `disable_public_network_access_post_deploy` works only with the wrapper's own zone variables. To use it, move
  every service that has an endpoint to its `*_private_dns_zone_id`.

**Upgrading a configuration that sets only the zone ID:** before provider 1.4.13 the zone ID alone
created the endpoint. Now add `create_keyvault_private_endpoint = true` or
`create_appconfig_private_endpoint = true` beside it. The existing endpoint is kept. Check first if
you set `persistent_storage_resource_group`: the provider then expects the Key Vault endpoint under
a different name, and creates a second one if yours was created under the cluster's name.

## Restricted networks (optional)

Set `air_gapped = true` when the cluster's subnet cannot reach Qumulo Nexus or MissionQ. The provisioner then skips those checks, and the cluster is not registered with Nexus, so Threat Detection is unavailable.

This does not cover a site without any access to Nexus. **The machine that runs Terraform still needs to reach Nexus** on every plan and apply. The provider copies the Qumulo Core packages from Nexus into a storage account it creates for the cluster, and the nodes install from there.

The subnet still needs to reach:

| Service | Used for |
|---|---|
| Azure Storage and Key Vault | Persistent storage, the package storage account, and the provisioner's inputs. The service endpoints every deployment needs cover these. |
| App Configuration | The provisioner's progress. Set `create_appconfig_private_endpoint = true`, or allow the `AppConfiguration` service tag. |
| The `AzureResourceManager` and `AzureActiveDirectory` service tags | Nodes and the provisioner sign in with their managed identity. |
| `packages.microsoft.com` and `aka.ms` | Nodes and the provisioner install the Azure CLI. |
| Operating system package repositories | Point the image at a mirror the subnet can reach, in a custom image (`custom_image_id`) or with a `pre_run` hook. |

The package storage account accepts requests from any network, and reading a package needs a signed link. NeuralSearch downloads its software from the internet at first boot, so it does not install in such a subnet.

## Encrypting with your own key (optional)

By default Azure encrypts the cluster's disks and storage accounts with Microsoft-managed keys. To use a key of your own, set three values:

```hcl
key_vault_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults/my-vault/keys/my-key"
disk_encryption_set_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo/providers/Microsoft.Compute/diskEncryptionSets/rg-qumulo-disk-encryption"
storage_encryption_identity_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-qumulo/providers/Microsoft.ManagedIdentity/userAssignedIdentities/rg-qumulo-storage-encryption"
```

- `key_vault_key_id` is the key, without a key version.
- `disk_encryption_set_id` is the disk encryption set that gives the disks access to the key.
- `storage_encryption_identity_id` is the managed identity that gives the storage accounts access to the key.

**Making the set and the identity.** Set `key_vault_key_id` and apply [`tools/least-privilege`](tools/least-privilege/README.md) before the wrapper. It makes both, gives them access to the key, and prints all three values in its `wrapper_tfvars` output. To make them yourself, follow **Encryption with your own key** in [PERMISSIONS.md](tools/least-privilege/PERMISSIONS.md#optional-grants).

The key encrypts every node disk, the provisioner's disk, the disk of a NeuralSearch appliance, and the storage accounts that hold the cluster's data. The package storage account of an [air-gapped deployment](#restricted-networks-optional), which holds only Qumulo Core packages, keeps Microsoft-managed keys. This setting is separate from `key_vault_id`, the vault that holds the cluster's secrets; the two may name different vaults.

> ⚠️ **Decide before the first apply.** The plan refuses to add any of the three values to an existing cluster or to change them. Removing the three lines later does not decrypt anything: the cluster keeps its key. Never delete or disable the key, its vault, the set, or the identity while the cluster exists, and never remove their access to the key: the cluster loses access to its data.

The provider checks these requirements when the apply starts, and creates nothing if one is not met:

- The vault uses Azure role-based access control, not access policies.
- Soft delete and purge protection are on. Azure does not allow purge protection to be turned off again.
- The vault is in the cluster's subscription and region.
- A vault with a firewall allows trusted Microsoft services to bypass it. Neither the cluster's subnet nor the machine that runs Terraform needs access to this vault.
- The key is enabled, and is an RSA or RSA-HSM key of 2048, 3072, or 4096 bits.
- The set and the identity exist in the cluster's subscription. The set is in the cluster's region and uses the key.

The provider does not check that the set and the identity have access to the key.

**Permissions.** The identity that runs Terraform needs to read the vault, the key, and the set, and to read and assign the identity. It needs no right to assign roles on the vault. `tools/least-privilege` grants this.

**Rotation.** Storage accounts follow the newest version of the key. Disks do too when the set has automatic key rotation on, as the one from `tools/least-privilege` does. Rotating the key in the vault needs no apply.

**Destroy** leaves the set, the identity, their access to the key, the vault, and the key in place. If a cluster's apply created its resource group, destroying that cluster deletes the group with everything in it, so don't keep another cluster's set or identity there.

**Clusters adopted from azure-terraform-cnq.** Leave all three values null. The import reads the key from the cluster's disks, and the provider goes on managing the cluster's own disk encryption set. A NeuralSearch appliance added to such a cluster keeps Microsoft-managed keys. If you deploy with `tools/least-privilege`, set `adopted_encryption = true` in its `terraform.tfvars`; without it, tag changes and destroy fail. Destroy deletes the set and keeps the legacy storage identity. Unless the identity that runs Terraform can also remove role assignments on the vault, the set's role assignments stay there, and the provider logs a warning, visible with `TF_LOG=WARN`. Remove them by hand.

## Staggering node maintenance windows (optional)

A patching tool that selects VMs by tag, such as Azure Update Manager, reboots every VM with the same tag value in the same window. If all nodes share a value, the cluster loses quorum. `node_tags` gives each node VM its own value:

```hcl
node_count = 3

tags = {
  maintenanceWindow = "other-0600"
}

node_tags = {
  maintenanceWindow = ["sun-0200", "sun-0300", "sun-0400"]
}
```

- **One value per node:** the first node VM gets the first value, and so on. Each list needs at least `node_count` values, or the plan fails. When you raise `node_count`, extend the list in the same apply. Added nodes take the next values, and existing nodes keep theirs.
- **Set the key in `tags` too,** with a value that no node uses. The provisioner VM, the NeuralSearch VM, disks, and network interfaces keep that value, so a policy that requires the tag still passes.
- **Space the windows** so that each node can patch, reboot, and rejoin before the next one starts. About an hour is a reasonable start. The tags only set when a reboot starts, so also have the patching tool wait until the cluster is healthy.
- **Node replacement:** the new nodes take the values from the start of each list, so an old node and its replacement carry the same value while both exist. Do not replace nodes during a patch window.
- **Adopted clusters:** the provider cannot tell the order of nodes that another tool created, so it refuses `node_tags` on them until their nodes are replaced.

## Limiting which networks can reach the cluster

`allow_cidrs` adds networks that can reach the cluster. It doesn't block the networks that Azure already allows.

The provider puts a network security group (NSG) on every node, with rules that allow the ranges in `allow_cidrs`. Every NSG also has a built-in Azure rule, `AllowVnetInBound`, that allows all traffic from the `VirtualNetwork` service tag: the cluster's VNet, peered VNets, and on-premises ranges connected through VPN or ExpressRoute. A client on any of those networks can reach every port the nodes listen on, SSH included, even when `allow_cidrs` leaves it out. The same is true of `ns_allow_cidrs` and the NeuralSearch appliance.

To limit access from those networks, put the rules in an NSG on the cluster's subnet, which this module doesn't manage:

1. Allow all traffic from the cluster's subnet to itself. The nodes, the provisioner, and the NeuralSearch appliance need it.
2. Allow your client and management networks, and any cluster that replicates with this one, on the ports they use.
3. Deny all other traffic from `VirtualNetwork`, with a higher priority number than the allow rules.

A subnet rule limits the nodes' rules and doesn't replace them. Keep `allow_cidrs` set to include the cluster's subnet and any client range outside the `VirtualNetwork` tag.

## NeuralSearch (optional)

Qumulo NeuralSearch is a single-VM search appliance that indexes the files on this cluster. The wrapper deploys it with the `qumulo_neuralsearch_azure` provider resource (`neuralsearch.tf`), which needs qumulo provider 1.4.26 or later. It is off by default.

### Enabling

Set these variables in `terraform.tfvars`. See `examples/azure-neuralsearch.tf` for a complete example.

```hcl
ns_provision           = true
ns_resource_group_name = null # null keeps <resource_group_name>-search
ns_allow_cidrs         = null # null adds no ranges beyond the VirtualNetwork service tag
ns_vm_type             = null # null keeps the provider default, Standard_D16as_v5
```

Clients in the cluster VNet, peered VNets, and on-premises ranges connected through VPN or ExpressRoute can reach the UI on TCP 443. `ns_allow_cidrs` adds other CIDR blocks and doesn't limit those networks: see [Limiting which networks can reach the cluster](#limiting-which-networks-can-reach-the-cluster). The appliance has no public IP.

### Networking requirements

- **Outbound HTTPS at first boot.** The appliance downloads and installs everything on first boot. The subnet must allow outbound HTTPS (typically through a NAT gateway) to `qumulo-neuralsearch.s3.us-west-2.amazonaws.com`, `get.docker.com`, `download.docker.com`, `public.ecr.aws`, and the Ubuntu package mirrors. Without it the appliance never finishes bootstrapping and the apply waits until the provider timeout.
- **Azure agent connectivity.** The provider checks first boot by running a command on the VM through Azure Run Command, so the VM needs its normal Azure agent connectivity.
- **Appliance to cluster.** The appliance reaches the cluster on TCP 8000 (the Qumulo REST API) and over NFS. The default cluster `allow_cidrs` (the subnet's address prefixes) already covers this because the appliance sits in the same subnet. If you set `allow_cidrs` explicitly, make sure it includes the subnet.

### Resource group

The appliance is created in its own resource group, `<resource_group_name>-search` unless you set `ns_resource_group_name`. The provider creates the group if it does not exist, and never changes or deletes one that does. An existing group must be in the cluster's region, because the appliance is created in the group's region. The cluster resource group must stay dedicated to the cluster (see the floating-IP reconciler note in `main.tf`), so the wrapper refuses it here. A deployer set up with [`tools/least-privilege`](tools/least-privilege/README.md) needs rights on this group too: re-apply that module with `ns_provision = true` first. Deletion protection follows `deletion_protection`. When it is `true`, the appliance VM carries a CanNotDelete lock and `terraform destroy` is refused until you set it to `false` and apply.

### Cost

The appliance has a 1 TiB Premium SSD OS disk. The provider raises it to the P50 performance tier, and Azure bills it at the P50 rate. The default VM size, Standard_D16as_v5, has 16 vCPU and 64 GiB of memory.

### Accessing the appliance

Password login is disabled. There are two ways in.

- **Azure Run Command.** The VM name is the last segment of the `neuralsearch_vm_id` output.

  ```bash
  az vm run-command invoke --resource-group <cluster_rg>-search --name <vm-name> \
    --command-id RunShellScript --scripts "systemctl status neuralsearch"
  ```

- **SSH.** Set `ssh_public_key_path` and connect as `qsadmin` from inside the VNet. Without `ssh_public_key_path` there is no SSH access.

### First-boot setup

1. Open the `neuralsearch_ui_url` output in a browser. The UI presents a self-signed certificate at first, so expect a certificate warning.
2. In the setup wizard, enter the cluster REST endpoint (`https://<cluster-ip>:8000`), an API key, and the NFS export host. Terraform does not pass cluster credentials to the appliance. The search index is stored on the cluster in the `/.neuralsearch` NFS export.
3. Sign in with a cluster account (password or SSO) that holds the Administrators or Observers role.

### Limitations

`qumulo_neuralsearch_azure` does not support `terraform import`. Changing `ns_resource_group_name` or `ssh_public_key_path` replaces the appliance. Changing `ns_vm_type` resizes it in place with qumulo provider 1.4.32 or later (search is down for about 5 to 10 minutes) and replaces it with earlier versions.

## Terraform Documentation

> ℹ️ **Note:** Requirements, Inputs, and Outputs below are hand-maintained (this repository does not yet run `terraform-docs` in CI). Keep them in sync with `variables.tf` / `outputs.tf` when either changes.

## Requirements

| Name | Version |
|------|---------|
| <a name="requirement_terraform"></a> [terraform](#requirement\_terraform) | >= 1.12.0 |
| <a name="requirement_azapi"></a> [azapi](#requirement\_azapi) | ~> 2.0 |
| <a name="requirement_azurerm"></a> [azurerm](#requirement\_azurerm) | >= 3.0 |
| <a name="requirement_null"></a> [null](#requirement\_null) | >= 3.1 |
| <a name="requirement_random"></a> [random](#requirement\_random) | >= 3.1 |
| <a name="requirement_qumulo"></a> [qumulo](#requirement\_qumulo) | >= 1.5.1 |

## Inputs

| Name | Description | Type | Default | Required |
|------|-------------|------|---------|:--------:|
| <a name="input_admin_pwd_or_keyvault_secret_id"></a> [admin\_pwd\_or\_keyvault\_secret\_id](#input\_admin\_pwd\_or\_keyvault\_secret\_id) | Provide either a plaintext administrator password, the resource ID of an Azure Key Vault secret (`<key_vault_resource_id>/secrets/<secret_name>`), or a Key Vault secret URI (`https://<vault>.vault.azure.net/secrets/<secret_name>/<version>`). The URI's optional `/<version>` segment is accepted but ignored -- Terraform always reads the secret's current/latest version, even if an older version is named. This value is write-only, so Terraform never stores it in state, but its current value is resupplied to the provider on every apply that touches this resource (not just creation), since node/vm\_type changes must authenticate to the existing cluster with it. It does NOT itself rotate an already-running cluster's password -- use the Qumulo UI or qumulo-cli to change the password after creation, and update the Key Vault secret to match (or vice versa) any time you do. **Warning:** there is no pre-flight check that this value matches an existing cluster's actual password -- if it has drifted out of sync, an apply that needs to authenticate to that cluster (scaling, vm\_type changes, etc.) can fail partway through with no automatic cleanup. Verify the two match before applying changes to an existing cluster. | `string` | n/a | yes |
| <a name="input_air_gapped"></a> [air\_gapped](#input\_air\_gapped) | OPTIONAL: Set `true` when the cluster's subnet cannot reach Qumulo Nexus or MissionQ. The cluster is then not registered with Nexus, so Threat Detection is unavailable. The machine that runs Terraform still needs to reach Nexus: the provider copies the Qumulo Core packages from there into a storage account named after `deployment_unique_name`, and the nodes install from it. Setting this back to `false` registers the cluster on the next apply. See "Restricted networks" in the README. | `bool` | `null` | no |
| <a name="input_allow_cidrs"></a> [allow\_cidrs](#input\_allow\_cidrs) | OPTIONAL: CIDR blocks allowed to access the cluster, in addition to the VirtualNetwork service tag (the VNet, peered VNets, and VPN or ExpressRoute on-premises ranges), which Azure always allows. Defaults to the cluster subnet's address prefixes. Doesn't block other clients on those networks: see "Limiting which networks can reach the cluster" in the README. | `list(string)` | `null` | no |
| <a name="input_appconfig_private_dns_zone_id"></a> [appconfig\_private\_dns\_zone\_id](#input\_appconfig\_private\_dns\_zone\_id) | OPTIONAL: Full resource ID of the `privatelink.azconfig.io` (public) / `privatelink.azconfig.azure.us` (US Gov) private DNS zone; the wrapper creates the App Configuration endpoint's A record. Requires `create_appconfig_private_endpoint`; same subscription as the other zones. | `string` | `null` | no |
| <a name="input_availability_zones"></a> [availability\_zones](#input\_availability\_zones) | OPTIONAL: Availability zones for deployment, e.g. `["1", "2", "3"]`. Omit for zoneless regions. Zone support is validated dynamically by the provider. | `list(string)` | `null` | no |
| <a name="input_azure_environment"></a> [azure\_environment](#input\_azure\_environment) | OPTIONAL: Azure cloud environment (`"public"` or `"usgovernment"`) for the qumulo, azurerm, and azapi providers. | `string` | `"public"` | no |
| <a name="input_azure_subscription_id"></a> [azure\_subscription\_id](#input\_azure\_subscription\_id) | Azure subscription ID. Required -- the qumulo provider only falls back to the `ARM_SUBSCRIPTION_ID` environment variable, not the active Azure CLI context, so `az login` alone is not sufficient. | `string` | n/a | yes |
| <a name="input_blob_private_dns_zone_id"></a> [blob\_private\_dns\_zone\_id](#input\_blob\_private\_dns\_zone\_id) | OPTIONAL: Full resource ID of the `privatelink.blob.core.windows.net` (public) / `privatelink.blob.core.usgovcloudapi.net` (US Gov) private DNS zone; the wrapper creates one A record per storage-account private endpoint. Requires `create_storage_private_endpoint`; same subscription as the Key Vault zone. Leave null on the external-DNS (e.g. Infoblox) path. | `string` | `null` | no |
| <a name="input_capacity_reservation_group_id"></a> [capacity\_reservation\_group\_id](#input\_capacity\_reservation\_group\_id) | OPTIONAL: Full resource ID of an Azure capacity reservation group (`/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/capacityReservationGroups/<name>`, case-insensitive). Every node VM the provider creates after this is set -- cluster create, scale-out, and node replacement -- is associated with the group, and Azure matches each to the group's reservation for its VM size and availability zone. Existing nodes are never re-associated, so adding, changing, or removing this is an in-place change that only affects node VMs created later. The group needs a reservation for the cluster's `vm_type` in each availability zone the cluster uses, and changing `vm_type` needs a reservation for the new size first. The provisioner VM never uses the group. The deploying identity needs `Microsoft.Compute/capacityReservationGroups/deploy/action` on the group. Requires provider 1.4.26 or later. | `string` | `null` | no |
| <a name="input_cluster_fqdn"></a> [cluster\_fqdn](#input\_cluster\_fqdn) | OPTIONAL: Fully qualified domain name for Qumulo Core authoritative DNS. When set, the cluster answers DNS queries with floating IPs. | `string` | `null` | no |
| <a name="input_cluster_name"></a> [cluster\_name](#input\_cluster\_name) | Name of the Qumulo cluster as it appears in qfsd and the UI (2-15 characters; case preserved; dash allowed if not first or last character). | `string` | n/a | yes |
| <a name="input_cluster_node_identity_id"></a> [cluster\_node\_identity\_id](#input\_cluster\_node\_identity\_id) | OPTIONAL: Resource ID of a user-assigned managed identity for cluster nodes. If omitted, the provider creates one. `tools/least-privilege` grants it the roles it needs. | `string` | `null` | no |
| <a name="input_cluster_product_type"></a> [cluster\_product\_type](#input\_cluster\_product\_type) | Cluster storage product type (immutable after creation). HOT: Optimized for frequently accessed data. COLD: Optimized for archival/infrequently accessed data. | `string` | n/a | yes |
| <a name="input_cluster_stall_window"></a> [cluster\_stall\_window](#input\_cluster\_stall\_window) | OPTIONAL: How long the provisioner lets the cluster report no change at all before it gives up on a node addition, removal, or replacement -- a duration such as `"20m"`, `"45m"` or `"2h"`. Passed to the qumulo provider's cluster\_stall\_window; null keeps the provider default of 20m. This bounds silence, not work: while quorum, membership, or the restriper keep changing, the operation runs for as long as it needs, so there is no overall maximum. Raise it for clusters whose membership changes settle slowly. The provider refuses values under 1m and warns under 5m: a short window can abandon an apply partway through an operation that was still progressing, leaving the cluster mid-change. Requires provider 1.4.14 or later. | `string` | `null` | no |
| <a name="input_cluster_uuid"></a> [cluster\_uuid](#input\_cluster\_uuid) | OPTIONAL: UUID of an existing Qumulo cluster to import/adopt, for the rare case where the cluster's UUID cannot be auto-recovered. Leave null for new deployments. | `string` | `null` | no |
| <a name="input_cluster_version"></a> [cluster\_version](#input\_cluster\_version) | OPTIONAL: Qumulo software version. Defaults to latest. Immutable after creation. Upgrade version via cluster UI/API. | `string` | `null` | no |
| <a name="input_create_appconfig_private_endpoint"></a> [create\_appconfig\_private\_endpoint](#input\_create\_appconfig\_private\_endpoint) | OPTIONAL: Private endpoint for the App Configuration store; leave false to keep it on its public endpoint -- see [Private networking (post-deployment)](#private-networking-post-deployment). | `bool` | `false` | no |
| <a name="input_create_keyvault_private_endpoint"></a> [create\_keyvault\_private\_endpoint](#input\_create\_keyvault\_private\_endpoint) | OPTIONAL: Private endpoint for the Key Vault -- see [Private networking (post-deployment)](#private-networking-post-deployment). Conflicts with `key_vault_id`. | `bool` | `false` | no |
| <a name="input_create_storage_private_endpoint"></a> [create\_storage\_private\_endpoint](#input\_create\_storage\_private\_endpoint) | OPTIONAL: Private endpoints for the cluster's storage accounts (one per account) -- see [Private networking (post-deployment)](#private-networking-post-deployment). | `bool` | `false` | no |
| <a name="input_custom_image_id"></a> [custom\_image\_id](#input\_custom\_image\_id) | OPTIONAL: Custom VM image resource ID for cluster nodes. Also supplies the provisioner's image -- there is no separate provisioner\_custom\_image\_id. If omitted, the default Qumulo image (Ubuntu) is used. | `string` | `null` | no |
| <a name="input_deletion_protection"></a> [deletion\_protection](#input\_deletion\_protection) | Protects the cluster's VMs and storage accounts from deletion with CanNotDelete management locks. | `bool` | `true` | no |
| <a name="input_deployment_name"></a> [deployment\_name](#input\_deployment\_name) | Lowercase seed for Azure resource names (2-15 characters: lowercase letters, digits, interior hyphens). | `string` | n/a | yes |
| <a name="input_disable_appconfig_public_network_access"></a> [disable\_appconfig\_public\_network\_access](#input\_disable\_appconfig\_public\_network\_access) | OPTIONAL: Disable public network access to the App Configuration store the provider creates, while the cluster is being created. Requires `private_link_appconfig_dns_zone_id`. Not tested with a cluster create, and may fail there. Changing it on an existing cluster changes nothing in Azure -- see [Zones the provider registers](#zones-the-provider-registers). | `bool` | `null` | no |
| <a name="input_disable_keyvault_public_network_access"></a> [disable\_keyvault\_public\_network\_access](#input\_disable\_keyvault\_public\_network\_access) | OPTIONAL: Disable public network access to the Key Vault the provider creates, while the cluster is being created. Requires `private_link_keyvault_dns_zone_id`. Terraform must then run from a network that reaches the Key Vault's private endpoint. Changing it on an existing cluster changes nothing in Azure -- see [Zones the provider registers](#zones-the-provider-registers). | `bool` | `null` | no |
| <a name="input_disable_public_network_access_post_deploy"></a> [disable\_public\_network\_access\_post\_deploy](#input\_disable\_public\_network\_access\_post\_deploy) | OPTIONAL: Disable public access, as the last step of the apply, on each service whose `create_*_private_endpoint` flag is set. Azure DNS path only (each enabled service needs its zone ID); external-DNS callers lock down from their own tooling via the `private_endpoints` output. | `bool` | `false` | no |
| <a name="input_disk_encryption_set_id"></a> [disk\_encryption\_set\_id](#input\_disk\_encryption\_set\_id) | OPTIONAL: Resource ID of the disk encryption set that encrypts every node disk, the provisioner's disk, and the NeuralSearch appliance's disk with the key in key\_vault\_key\_id. Required with that key, and set only with it. It cannot be added or changed after the first apply. tools/least-privilege makes the set and prints its ID. See the README. | `string` | `null` | no |
| <a name="input_floating_ip_count"></a> [floating\_ip\_count](#input\_floating\_ip\_count) | OPTIONAL: Number of floating IPs to assign to the cluster. Must be 0 (disabled) or between 3 and 100. Requires networking\_mode "host\_managed". Once a count has been applied, omitting this attribute keeps the previous value -- set it to 0 explicitly to remove floating IPs. | `number` | `3` | no |
| <a name="input_hooks_apply_watch"></a> [hooks\_apply\_watch](#input\_hooks\_apply\_watch) | OPTIONAL: Print progress during `terraform apply`: the VMs as they appear, the provisioner's status, and, while a hook is wired, the hooks' "[<hook\_name>] ..." lines from the VMs' boot-diagnostics serial logs. Needs the az CLI, logged in; the hook lines also need curl for the bash edition and the right to read boot diagnostics, which tools/least-privilege grants. See hooks-watch.tf. Set false to opt out. | `bool` | `true` | no |
| <a name="input_hooks_watch_shell"></a> [hooks\_watch\_shell](#input\_hooks\_watch\_shell) | OPTIONAL: Which shell runs the apply-side progress watch (see hooks\_apply\_watch): `"bash"` on Linux and macOS, `"powershell"` (Windows PowerShell 5.1) or `"pwsh"` (PowerShell 7) on Windows. Null picks powershell when Terraform runs on Windows and bash otherwise. | `string` | `null` | no |
| <a name="input_key_vault_id"></a> [key\_vault\_id](#input\_key\_vault\_id) | OPTIONAL: Full Azure resource ID of a customer-managed Key Vault. If omitted, the provider creates one. | `string` | `null` | no |
| <a name="input_key_vault_key_id"></a> [key\_vault\_key\_id](#input\_key\_vault\_key\_id) | OPTIONAL: Resource ID of a Key Vault key, without a key version, that encrypts every node disk, the provisioner's disk, the NeuralSearch appliance's disk, and the storage accounts that hold the cluster's data. Null keeps Microsoft-managed keys. Set it together with disk\_encryption\_set\_id and storage\_encryption\_identity\_id, before the first apply: it cannot be added to an existing cluster or changed. For a cluster adopted from azure-terraform-cnq, leave all three null. Separate from key\_vault\_id, the vault that holds the cluster's secrets. See the README. | `string` | `null` | no |
| <a name="input_keyvault_private_dns_zone_id"></a> [keyvault\_private\_dns\_zone\_id](#input\_keyvault\_private\_dns\_zone\_id) | OPTIONAL: Full resource ID of the `privatelink.vaultcore.azure.net` (public) / `privatelink.vaultcore.usgovcloudapi.net` (US Gov) private DNS zone; the wrapper creates the Key Vault endpoint's A record. Requires `create_keyvault_private_endpoint`; same subscription as the blob zone. Leave null on the external-DNS path. | `string` | `null` | no |
| <a name="input_location"></a> [location](#input\_location) | Azure region for deployment | `string` | n/a | yes |
| <a name="input_manage_dns_zone_vnet_links"></a> [manage\_dns\_zone\_vnet\_links](#input\_manage\_dns\_zone\_vnet\_links) | OPTIONAL: Link the supplied privatelink zones to the cluster VNet, after their records exist. Set false when the zones are already linked to this VNet (pre-linked hazard applies). | `bool` | `true` | no |
| <a name="input_marketplace_image"></a> [marketplace\_image](#input\_marketplace\_image) | OPTIONAL: Azure Marketplace image specification for cluster nodes. | `list(object({ publisher = string, offer = string, sku = string, version = string }))` | `null` | no |
| <a name="input_naming"></a> [naming](#input\_naming) | OPTIONAL: Custom naming templates for Azure resources. | `list(object({ storage_account = optional(string), vm_name = optional(string) }))` | `null` | no |
| <a name="input_networking_mode"></a> [networking\_mode](#input\_networking\_mode) | OPTIONAL: Network management mode for cluster nodes ("host\_managed" default or "qumulo\_managed"). | `string` | `null` | no |
| <a name="input_nexus_account_id"></a> [nexus\_account\_id](#input\_nexus\_account\_id) | OPTIONAL: Qumulo Nexus organization ID to onboard newly-created clusters to. Omit to let the provider auto-resolve the organization from the token's binding. | `number` | `null` | no |
| <a name="input_nexus_api_token_or_keyvault_secret_id"></a> [nexus\_api\_token\_or\_keyvault\_secret\_id](#input\_nexus\_api\_token\_or\_keyvault\_secret\_id) | REQUIRED unless QUMULO\_NEXUS\_API\_TOKEN is set in the environment: the qumulo provider refuses to run without a Nexus API token (since provider 1.4.24). Qumulo Nexus API token, provided as plaintext, an Azure Key Vault secret resource ID, or a Key Vault secret URI -- resolved the same way as `admin_pwd_or_keyvault_secret_id`. The provider auto-mints a per-cluster Nexus registration key and onboards new clusters to Nexus Fleet automatically. Null is accepted only so the token can come from QUMULO\_NEXUS\_API\_TOKEN instead; with neither, plan fails with "Missing Nexus API token". | `string` | `null` | no |
| <a name="input_node_count"></a> [node\_count](#input\_node\_count) | Number of nodes in the cluster. Valid values: 1 (single node), or 3-24. 2 is not supported, and 4 requires a single availability zone. | `number` | n/a | yes |
| <a name="input_node_hooks_files"></a> [node\_hooks\_files](#input\_node\_hooks\_files) | OPTIONAL: Advanced use only. Filenames (relative to the hooks/ directory) spliced into each node's boot script at pre\_run\_file / post\_run\_file anchors. Runs only on first boot. `override_file` replaces the entire node boot script. | `object({ pre_run_file = optional(string), post_run_file = optional(string), override_file = optional(string) })` | `null` | no |
| <a name="input_node_replacement_when_changed"></a> [node\_replacement\_when\_changed](#input\_node\_replacement\_when\_changed) | OPTIONAL: A pure change-trigger, not a real setting -- the value itself is never inspected. Edit it to any new value (e.g. today's date, a short note) with no other change to replace every node, with the same `vm_type` and `node_count`: the provider creates all the new nodes, moves the cluster to them in one step, then deletes the old ones. Node IP addresses change, and you need quota and free subnet addresses for twice the node count until the old nodes are gone. Use it to pick up a disk-layout or tunable fix that only applies to newly-built nodes. Requires a provider version that ships `node_replacement_when_changed` on `qumulo_filesystem_azure`. | `string` | `null` | no |
| <a name="input_node_tags"></a> [node\_tags](#input\_node\_tags) | OPTIONAL: Tag values that differ per node, for a patching tool that selects VMs by tag. Each key maps to a list with at least node\_count values: the first node VM gets the first value, the second node VM the second, and so on, in place of the tags value for that key. Only node VMs get them; every other resource keeps the tags value, so set the key in tags too, with a value that no node uses. A change retags the node VMs in place. See "Staggering node maintenance windows" in the README. | `map(list(string))` | `null` | no |
| <a name="input_ns_allow_cidrs"></a> [ns\_allow\_cidrs](#input\_ns\_allow\_cidrs) | OPTIONAL: CIDR blocks allowed to reach the NeuralSearch UI on TCP 443, in addition to the VirtualNetwork service tag (the VNet, peered VNets, and VPN or ExpressRoute on-premises ranges), which Azure always allows. Null adds no other ranges. | `list(string)` | `null` | no |
| <a name="input_ns_provision"></a> [ns\_provision](#input\_ns\_provision) | OPTIONAL: Deploy a Qumulo NeuralSearch appliance VM for this cluster, in the cluster's VNet and subnet and in a separate resource group (see ns\_resource\_group\_name). Requires qumulo provider 1.4.26 or later. | `bool` | `false` | no |
| <a name="input_ns_resource_group_name"></a> [ns\_resource\_group\_name](#input\_ns\_resource\_group\_name) | OPTIONAL: Resource group for the NeuralSearch appliance. Null keeps the provider default, <resource\_group\_name>-search. The provider creates the group if it does not exist; an existing group must be in the cluster's region. Changing it replaces the appliance. It must not be the cluster's resource group. | `string` | `null` | no |
| <a name="input_ns_vm_type"></a> [ns\_vm\_type](#input\_ns\_vm\_type) | OPTIONAL: Azure VM size for the NeuralSearch appliance. Null keeps the provider default, Standard_D16as_v5. | `string` | `null` | no |
| <a name="input_nsg_allow_ingress_icmp"></a> [nsg\_allow\_ingress\_icmp](#input\_nsg\_allow\_ingress\_icmp) | OPTIONAL: Enable ICMP ingress in the NSG rules the provider creates, for network diagnostics. | `bool` | `false` | no |
| <a name="input_package_url"></a> [package\_url](#input\_package\_url) | OPTIONAL: URL of the qumulo-core package the nodes install, in place of the one Qumulo Nexus serves for cluster\_version. The nodes download it directly, so the cluster's subnet must reach the URL. Requires cluster\_version. Setting it also skips the plan-time check that cluster\_version is a released version. A presigned URL carries a credential, so the value is sensitive here and reaches the provider's write-only package\_url, which never stores it in state. | `string` | `null` | no |
| <a name="input_persistent_storage_resource_group"></a> [persistent\_storage\_resource\_group](#input\_persistent\_storage\_resource\_group) | OPTIONAL: For clusters adopted from azure-terraform-cnq only: the resource group where that cluster's persistent storage accounts already live, when it differs from resource\_group\_name. It does not place anything: a new cluster's storage accounts and Key Vault are always created in resource\_group\_name. Leave it null for a new cluster; setting it there makes later updates and destroy look for the accounts in the wrong group and refuse to run. | `string` | `null` | no |
| <a name="input_private_link_appconfig_dns_zone_id"></a> [private\_link\_appconfig\_dns\_zone\_id](#input\_private\_link\_appconfig\_dns\_zone\_id) | OPTIONAL: Resource ID of the `privatelink.azconfig.io` private DNS zone the provider registers the App Configuration endpoint in. Requires `create_appconfig_private_endpoint = true`. Use either this or `appconfig_private_dns_zone_id` -- see [Zones the provider registers](#zones-the-provider-registers). | `string` | `null` | no |
| <a name="input_private_link_keyvault_dns_zone_id"></a> [private\_link\_keyvault\_dns\_zone\_id](#input\_private\_link\_keyvault\_dns\_zone\_id) | OPTIONAL: Resource ID of the `privatelink.vaultcore.azure.net` private DNS zone the provider registers the Key Vault endpoint in. Requires `create_keyvault_private_endpoint = true`. Use either this or `keyvault_private_dns_zone_id` -- see [Zones the provider registers](#zones-the-provider-registers). | `string` | `null` | no |
| <a name="input_provider_create_timeout_minutes"></a> [provider\_create\_timeout\_minutes](#input\_provider\_create\_timeout\_minutes) | OPTIONAL: Timeout override (in minutes) for cluster creation. Defaults to provider\_timeout\_minutes if unset. The provider's own built-in default (used only if the whole timeouts block were omitted) is 90 minutes. | `number` | `null` | no |
| <a name="input_provider_delete_timeout_minutes"></a> [provider\_delete\_timeout\_minutes](#input\_provider\_delete\_timeout\_minutes) | OPTIONAL: Timeout override (in minutes) for cluster deletion. Defaults to provider\_timeout\_minutes if unset. The provider's own built-in default (used only if the whole timeouts block were omitted) is 30 minutes. | `number` | `null` | no |
| <a name="input_provider_timeout_minutes"></a> [provider\_timeout\_minutes](#input\_provider\_timeout\_minutes) | The default timeout (in minutes) applied to any of create/update/delete not individually overridden by provider\_create\_timeout\_minutes / provider\_update\_timeout\_minutes / provider\_delete\_timeout\_minutes. | `number` | `30` | no |
| <a name="input_provider_update_timeout_minutes"></a> [provider\_update\_timeout\_minutes](#input\_provider\_update\_timeout\_minutes) | OPTIONAL: Timeout override (in minutes) for cluster updates (e.g. scaling, vm\_type changes). Defaults to provider\_timeout\_minutes if unset. The provider's own built-in default (used only if the whole timeouts block were omitted) is 60 minutes. | `number` | `null` | no |
| <a name="input_provisioner_hooks_files"></a> [provisioner\_hooks\_files](#input\_provisioner\_hooks\_files) | OPTIONAL: Advanced use only. Filenames (relative to the hooks/ directory) spliced into the provisioner's boot script at pre\_run\_file / post\_run\_file anchors. `override_file` replaces the entire provisioner boot script. | `object({ pre_run_file = optional(string), post_run_file = optional(string), override_file = optional(string) })` | `null` | no |
| <a name="input_provisioner_identity_id"></a> [provisioner\_identity\_id](#input\_provisioner\_identity\_id) | OPTIONAL: Resource ID of a user-assigned managed identity for the provisioner VM. If omitted, the provider creates one. `tools/least-privilege` grants it the roles it needs. | `string` | `null` | no |
| <a name="input_provisioner_marketplace_image"></a> [provisioner\_marketplace\_image](#input\_provisioner\_marketplace\_image) | OPTIONAL: Azure Marketplace image specification for the provisioner VM. | `list(object({ publisher = string, offer = string, sku = string, version = string }))` | `null` | no |
| <a name="input_provisioner_vm_type"></a> [provisioner\_vm\_type](#input\_provisioner\_vm\_type) | OPTIONAL: Azure VM size for the provisioner instance (used during deploy operations). Defaults to the provider's built-in default. | `string` | `null` | no |
| <a name="input_provisioning_timeout_minutes"></a> [provisioning\_timeout\_minutes](#input\_provisioning\_timeout\_minutes) | OPTIONAL, DEPRECATED: ignored by provider 1.4.15 and later, which bound create, scale, and replacement only by the operation timeouts (provider\_timeout\_minutes and the per-operation provider\_\*\_timeout\_minutes overrides) plus cluster\_stall\_window for cluster-side stalls. Still passed through for configuration compatibility; setting it on 1.4.15+ produces a deprecation warning at every plan, so leave it null. Remove it from configurations and size provider\_timeout\_minutes for the platform's worst case instead. | `number` | `null` | no |
| <a name="input_resource_group_name"></a> [resource\_group\_name](#input\_resource\_group\_name) | Name of this deployment's Azure resource group, used exactly as given. The provider creates the group if absent; alternatively, pre-create it -- along with resources for the deployment such as the Key Vault (see `key_vault_id`) -- when RBAC grants or policy exemptions must exist before the first apply. Do not share the group with any other VMs. **On Qumulo Core versions below 7.10.1 this is a hard requirement**: the floating-IP reconciler on those versions strips secondary IPs from every NIC in the group it does not recognize (a plan-time warning reports this whenever the version to be installed -- explicit `cluster_version` or auto-selected latest -- is below 7.10.1). Versions 7.10.1 and later touch only addresses the cluster owns. | `string` | n/a | yes |
| <a name="input_soft_capacity_limit_tb"></a> [soft\_capacity\_limit\_tb](#input\_soft\_capacity\_limit\_tb) | OPTIONAL: Soft capacity limit in TB (50 to 10000). Default is 500TB. Can be increased to add storage, but cannot be decreased. It's like a quota, unused capacity is not billed. | `number` | `500` | no |
| <a name="input_ssh_public_key_id"></a> [ssh\_public\_key\_id](#input\_ssh\_public\_key\_id) | REQUIRED unless the legacy `ssh_public_key_path` is set: Resource ID of the Azure SSH key (`Microsoft.Compute/sshPublicKeys`) whose public key is installed on the cluster nodes, e.g. `/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/sshPublicKeys/<name>`. This is the preferred way to supply the key. Create one with `az sshkey create`, generating a new key pair or uploading an existing public key; the private key stays with you. Must be in `azure_subscription_id`. Exactly one of this and `ssh_public_key_path` must be set. See [SSH access to cluster nodes](#ssh-access-to-cluster-nodes). | `string` | `null` | no |
| <a name="input_ssh_public_key_path"></a> [ssh\_public\_key\_path](#input\_ssh\_public\_key\_path) | LEGACY: Path to a local SSH public key file for SSH access to cluster nodes, e.g. `"~/.ssh/id_rsa.pub"`, kept for configurations written before `ssh_public_key_id` existed. Prefer `ssh_public_key_id`; exactly one of the two must be set. The file's contents are read on the host running Terraform and passed to the provider; `~` is expanded to the home directory. Do not set this to the key content itself. | `string` | `null` | no |
| <a name="input_storage_class"></a> [storage\_class](#input\_storage\_class) | OPTIONAL: Storage backing the cluster's persistent data. HOT supports STANDARD and INTELLIGENT\_TIERING. Defaults to the provider's built-in default for the chosen cluster\_product\_type. | `string` | `null` | no |
| <a name="input_storage_encryption_identity_id"></a> [storage\_encryption\_identity\_id](#input\_storage\_encryption\_identity\_id) | OPTIONAL: Resource ID of the user-assigned managed identity that the cluster's storage accounts use to reach the key in key\_vault\_key\_id. Required with that key, and set only with it. It cannot be added or changed after the first apply. tools/least-privilege makes the identity and prints its ID. See the README. | `string` | `null` | no |
| <a name="input_storage_replication_type"></a> [storage\_replication\_type](#input\_storage\_replication\_type) | OPTIONAL: Azure storage replication type (immutable after creation). LRS or ZRS. | `string` | `null` | no |
| <a name="input_subnet_id"></a> [subnet\_id](#input\_subnet\_id) | Full Azure resource ID of the subnet. The cluster's storage accounts are restricted to this subnet. The subnet must have the Microsoft.KeyVault and Microsoft.Storage service endpoints enabled. | `string` | n/a | yes |
| <a name="input_tags"></a> [tags](#input\_tags) | OPTIONAL: Tags to apply to all Azure resources created for this cluster. | `map(string)` | `null` | no |
| <a name="input_vm_type"></a> [vm\_type](#input\_vm\_type) | Azure VM size for cluster nodes. Only L-series storage-optimized VMs are supported (e.g. Standard\_L8s\_v4). | `string` | n/a | yes |

## Outputs

| Name | Description |
|------|-------------|
| <a name="output_cluster_name"></a> [cluster\_name](#output\_cluster\_name) | Name of the Qumulo cluster |
| <a name="output_cluster_uuid"></a> [cluster\_uuid](#output\_cluster\_uuid) | UUID of the Qumulo cluster |
| <a name="output_deployment_unique_name"></a> [deployment\_unique\_name](#output\_deployment\_unique\_name) | Unique deployment identifier |
| <a name="output_endpoint_ips"></a> [endpoint\_ips](#output\_endpoint\_ips) | Client-facing IPs. Floating IPs if configured, otherwise primary node IPs. |
| <a name="output_endpoints"></a> [endpoints](#output\_endpoints) | Connection endpoints for various protocols |
| <a name="output_neuralsearch_private_ip"></a> [neuralsearch\_private\_ip](#output\_neuralsearch\_private\_ip) | Private IP address of the NeuralSearch appliance. Null when ns_provision is false. |
| <a name="output_neuralsearch_ui_url"></a> [neuralsearch\_ui\_url](#output\_neuralsearch\_ui\_url) | HTTPS URL of the NeuralSearch web UI (private IP, self-signed certificate). Null when ns_provision is false. |
| <a name="output_neuralsearch_vm_id"></a> [neuralsearch\_vm\_id](#output\_neuralsearch\_vm\_id) | Azure resource ID of the NeuralSearch appliance VM. Null when ns_provision is false. |
| <a name="output_private_dns_records"></a> [private\_dns\_records](#output\_private\_dns\_records) | fqdn -> private IP of the Azure Private DNS A records the wrapper created. Empty on the external-DNS path. |
| <a name="output_private_endpoints"></a> [private\_endpoints](#output\_private\_endpoints) | Descriptors of every private endpoint serving this deployment (storage accounts, Key Vault, App Configuration). The feed for external DNS systems such as Infoblox. |
| <a name="output_primary_ips"></a> [primary\_ips](#output\_primary\_ips) | Per-node primary IPs. Use these directly when no floating IPs are configured, or for per-node access. |
| <a name="output_provisioner_log_url"></a> [provisioner\_log\_url](#output\_provisioner\_log\_url) | Azure portal deep link to this deployment's provisioner log workspace (table `QumuloProvisioner_CL`, 30-day retention). Opens the workspace's Logs blade, not the log content directly -- the portal may first show a "Queries hub" gallery; dismiss it (its close/X control), then run `QumuloProvisioner_CL \| order by TimeGenerated asc \| project TimeGenerated, RawData` in the query editor to see the log. The provisioner VM is deleted after the operation completes, so this workspace is the only place the log survives; `tools/get-provisioner-log.sh`/`.ps1` run that same query via the CLI and write the result straight to a text file, skipping the portal UI entirely. |
| <a name="output_resource_group_unique_name"></a> [resource\_group\_unique\_name](#output\_resource\_group\_unique\_name) | The deployment's Azure resource group name (`resource_group_name` verbatim; retained under this name so existing tooling keeps working). |
| <a name="output_soft_capacity_limit_tb"></a> [soft\_capacity\_limit\_tb](#output\_soft\_capacity\_limit\_tb) | Total capacity the cluster may consume.  Only used capacity is billed. |

---

## About This Repository
This repository uses the [MIT license](LICENSE). All contents Copyright &copy; 2026 [Qumulo, Inc.](https://qumulo.com), except where specified. All trademarks are property of their respective owners.
<!-- END_TF_DOCS -->
