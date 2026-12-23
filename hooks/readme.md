## NOTE:
Place pre-run or post-run files here.  The hook for pre/post run files points to this directory.

## WARNING:
You may also place entire boot script override files here.  Customizing the boot script comes with significant risk.  We recommend you collaborate with your Qumulo SE if you need to customize the boot script for an instance deployed by the Qumulo Provider.  In most cases pre-run or post-run additions will provide the necessary customization.

## Hook contract

Hooks are not standalone scripts: each pre/post hook file is inlined verbatim
into a single `bash -xe -o pipefail` boot script per VM role. Every hook in a
chain must therefore be **bash**, and the chain must remain valid when merged:

- No shebang line and no top-level `exit` -- either would belong to the whole
  boot script, not the hook. (`override_file` is the exception: it replaces the
  entire script and should be a complete standalone script.)
- Anything that may fail runs in a condition context (`if`, `while`, `|| true`)
  so `-e` cannot abort the boot.
- Namespace functions and any non-`local` variables with the hook's own name
  (`wait_for_<hook>...`): chained hooks share one shell.
- Log progress as `[<hook_name>] message`, where `hook_name` is the file name
  without `.sh` and with dashes as underscores (`wait-for-x.sh` logs
  `[wait_for_x]`), and write it to both stdout and `/dev/console` so boot
  diagnostics captures it. A waiting hook logs at least once a minute. While a
  `terraform apply` boots VMs with hooks wired, the wrapper tails those lines
  from every VM's boot-diagnostics serial log into the apply output
  (hooks-watch.tf, needs the az CLI, plus curl for the bash edition, and
  `virtualMachines/retrieveBootDiagnosticsData/action`, which tools/least-privilege
  grants; `hooks_apply_watch = false` opts out). The
  watch runs under bash on Linux and macOS and under PowerShell on Windows;
  `hooks_watch_shell` overrides the choice. Outside an apply,
  `tools/hooks/watch-hooks.sh [<resource-group>]` or
  `tools\hooks\watch-hooks.ps1 [-ResourceGroup <name>]` shows the same lines.

Windows (CRLF) line endings are fine: the wrapper converts them to LF when it
inlines a hook, since bash cannot run a script with carriage returns.

Terraform enforces the cheap parts at plan time (`.sh` suffix, no shebang).
Check the rest -- including that the merged chain parses -- with:

```
tools/validate-hooks.sh <hook-file> [<hook-file> ...]
```

## Chaining hooks

`node_hooks_files` and `provisioner_hooks_files` accept `pre_run_files` /
`post_run_files` lists (the singular `pre_run_file` / `post_run_file` remain
for one hook). Listed files are inlined into the boot script in order, each
under a banner naming its file. For example, a locked-down RHEL BYOS
environment chains, in order: wait for the platform's own provisioning to
finish, wait for private-endpoint DNS, then wait for the subscription
entitlement. `wait-for-private-endpoints.sh` waits only on the services set at
its top (see its section below):

```hcl
provisioner_hooks_files = {
  pre_run_files = [
    "wait-for-provisioning-complete.sh",
    "wait-for-private-endpoints.sh",
    "wait-for-rhel-entitlement.sh",
  ]
}
node_hooks_files = {
  pre_run_files = [
    "wait-for-provisioning-complete.sh",
    "wait-for-rhel-entitlement.sh",
  ]
}
```
## Included hooks

### wait-for-provisioning-complete.sh (node or provisioner pre_run)

For environments where separate platform automation finishes preparing each VM
after boot: waits until a marker file exists on the VM's local disk. The path is
the one setting at the top of the hook, `/tmp/provisioning-complete` by default;
change it there, or assign `provisioning_complete_file` in an earlier chained
hook. The platform automation creates the file (`touch
/tmp/provisioning-complete` is enough) as its final step. No timeout of its own; the provider timeout of the running
operation is the backstop (see Timeouts below).
Logs to the serial console as `[wait_for_provisioning_complete]`.

### wait-for-private-endpoints.sh (provisioner pre_run)

For environments where your own platform automation adds private endpoints and
their DNS records to the deployment's storage accounts, Key Vault and/or App
Configuration store some time after the provider creates them, and then
disables public access. The hook holds the provisioner, before cluster create,
until every name of the listed services resolves inside the VNet to private
IPv4 addresses. A name counts as ready only when it resolves and **every** IPv4
address returned falls in one of the private ranges: a client may connect to
any address in the answer. IPv6 answers are ignored, and a name with no IPv4
answer is still unresolved.

The hook has two settings at its top. The private ranges:

```
wait_for_private_endpoints_private_ranges="${wait_for_private_endpoints_private_ranges-10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10}"
```

The default is the RFC 1918 ranges plus `100.64.0.0/10`, which Azure also
accepts as private VNet address space. If the VNet that holds your private
endpoints (a hub VNet, for example) uses other address space, set the list to
your ranges, as IPv4 CIDRs separated by spaces (commas and newlines work too).
Invalid entries are logged and skipped. Only an unset variable takes the
default: an explicitly empty value means no address counts as private, so every
listed name waits until the provider timeout. While it waits, the hook logs the address each pending name resolves
to, so an endpoint outside the ranges shows up in the log.

And which services to wait on:

```
wait_for_private_endpoints_services="${wait_for_private_endpoints_services-storage keyvault}"
```

Both settings can be changed in the hook, or assigned in an earlier hook of the
same `pre_run_files` chain (hooks are inlined in order). Valid service words are `storage`, `keyvault` and
`appconfig`. The default is
`storage keyvault`: cluster create needs the storage accounts and the Key
Vault, while App Configuration is not on that critical path, so it is off
unless you add it. An explicitly
empty value (`wait_for_private_endpoints_services=""`) means wait on nothing;
only an unset variable takes the default. The wrapper does
not work this out from your variables: whether a vault you pass in
`key_vault_id` sits behind a private endpoint is not something it can know.
List only the services your own automation puts behind private endpoints
before or while the cluster is created:

- Do not list a service whose private endpoint this wrapper creates
  (`create_storage_private_endpoint`, `create_keyvault_private_endpoint`,
  `create_appconfig_private_endpoint`). The provider creates those endpoints
  as its final step, after the cluster, so the hook would wait until the
  create timeout.
- A bring-your-own vault (`key_vault_id`) belongs in the list only if it is
  behind a private endpoint that your DNS serves.
- A service you leave public must not be listed: its names never resolve
  privately.

The names come from what the provider hands the provisioner: the storage
account endpoints from its storage URI list (so long or mixed-case deployment
names, `naming.storage_account` templates, any account count and Azure
Government endpoints are used as created), the vault host from the Key Vault
URI, and the App Configuration host from its endpoint. A listed service with
nothing to check is logged and skipped: `keyvault` or `appconfig` when the
provisioner has no URI for it, and `storage` when no endpoints can be read
from the URI list (a `WARNING` line, since that means the hook could not find
the accounts; it does not block). An unknown word is logged and ignored.

It logs the service list and the names at start, then every 30 seconds each
name still pending with what it resolved to (`public <address>` or
`unresolved`), and the elapsed time when it releases, all as
`[wait_for_private_endpoints] ...`. It has no timeout of its own: your DNS
automation must finish within the timeout of the running operation:
`provider_create_timeout_minutes` for the first create, and
`provider_update_timeout_minutes` for scale-out and node replacement, where
the provider adds or recreates names (each defaults to
`provider_timeout_minutes`; see Timeouts below).

Change from earlier versions: the hook used to release as soon as each name
resolved to any address, public included, and derived the storage account
names from the deployment name. A listed name that stays public now keeps the
hook waiting, so drop from the list any service you leave public. App
Configuration is no longer checked unless you add `appconfig` to the list.

```hcl
provisioner_hooks_files = {
  pre_run_file = "wait-for-private-endpoints.sh"
}
```

`ci/tests/test-wait-for-private-endpoints.sh` runs the hook against a faked
resolver.

### wait-for-rhel-entitlement.sh (node pre_run)

For RHEL BYOS images -- for example Red Hat gold images -- that boot before
their subscription entitlement is active. Package installation fails until Red
Hat content is reachable, so this hook blocks the node boot script until `dnf`
sees RHEL repositories and can refresh its cache. It never gives up on its
own; the provider timeout of the running operation bounds the wait (see
Timeouts below). Marketplace PAYG images include RHUI and do not need it.

Enable it for the cluster nodes:

```hcl
node_hooks_files = {
  pre_run_file = "wait-for-rhel-entitlement.sh"
}
```

The hook logs every poll to the VM serial console as
`[wait_for_rhel_entitlement] ...`; the apply-side hook watch (see "Hook
contract") shows the wait in the `terraform apply` output.

### Timeouts

These hooks wait inside every operation that boots a VM: the initial create,
node replacement (a `vm_type`, zone, or image change), scale-out, and the
provisioner VM of a scale-in. The provider's timeout for that operation is the
only bound on the wait, so size `provider_timeout_minutes` (or each
`provider_*_timeout_minutes`) for the platform's worst case -- not only the
create timeout. With the 30-minute default, a node replacement whose new nodes
each waited about five minutes ran out of time during the provider's final
read, and Terraform reported the apply as failed although the replacement had
completed.

Provider 1.4.14 replaced the fixed 10-minute membership wait that failed node
replacements (provider issue #796) with progress-based waits: once the new VMs
have booted, a node addition, removal, or replacement fails only after the
cluster has shown no change in quorum, membership, or restriper state for
`cluster_stall_window` (default 20m). The hooks do not touch that window.
Since provider 1.4.15 there are no separate provider-side status waits: the
provisioner waits for every node VM to answer, cluster-side progress is
bounded by `cluster_stall_window`, and everything else — including time spent
in node hooks — sits inside the operation timeout (`provider_timeout_minutes`
or its per-operation overrides), which is therefore the value to size for the
platform's worst case.
