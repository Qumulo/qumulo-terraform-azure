# CI scripts

Scripts for testing the wrapper's least-privilege path: deploy a real cluster as the deployer
identity that `tools/least-privilege` creates, holding only those grants, and fail on any call Azure
refuses. Workflows run the scripts in the commit under test. `tests/` holds local tests that need no
cloud access.

## `lifecycle.sh`

Runs one cluster lifecycle as the deployer:

1. plan and create
2. re-plan, which must show no changes
3. a tag edit
4. destroy
5. a leftovers check

Each Terraform command writes its provider log and stderr to a new log directory for the tripwire,
and adds each log's digest to `MANIFEST.sha256` there as its step ends.

- **Trust:** the code under test runs with the deployer's rights, as the same user as the script. It
  can read the deployer's tokens and change the logs, so the script defeats accidents, not a
  determined attacker, and the commit under test could change the script itself. The full commit
  hash pins exactly what runs; trust comes from who can push: only commits on the wrapper's own
  branches and tags (members with write access), each job on a fresh runner. The script checks
  that the commit is on one of those branches or tags, so commits from forks are refused.
- **Login:** `--auth msi` (a runner VM with the deployer identity attached, as customers run it) or
  `--auth oidc` (GitHub OIDC; needs `id-token: write`). The lane's letter (`m` or `o`) is part of the
  deployment name, the `ci_run` tag and the state key, so both lanes can run in one workflow run.
  In the oidc lane, az's login puts the short-lived federated token on its command line, so run that
  lane only on runners nobody else uses (GitHub-hosted or ephemeral).
- **Inputs:** run it under `env -i` with only:
  - `LP_TFVARS`, and `LP_BACKEND`, which may set only `storage_account_name`, `container_name` and
    `resource_group_name` (`use_azuread_auth = true` is accepted and ignored);
  - the deployer's `ARM_CLIENT_ID`, `ARM_TENANT_ID` and `ARM_SUBSCRIPTION_ID`;
  - in the oidc lane, `ACTIONS_ID_TOKEN_REQUEST_URL` and `ACTIONS_ID_TOKEN_REQUEST_TOKEN` (nothing
    the script starts inherits them);
  - for `rotate-ssh-key`, `LP_ROTATE_SSH_KEY_ID`;
  - on Actions runners, `RUNNER_TRACKING_ID`, so the runner can still stop the script's processes
    when the job ends; optionally `TMPDIR`.

  The header documents every argument. `--log-dir` must not exist yet.
- **Main and release runs:** pass `--require-merged`, and the commit must also be on `main` or carry a
  tag. A pull request head is on a branch only, so leave it off for those runs.
- **The apply lock:** runs share the fixed resource group, which takes one deployment at a time. Before
  `init` the script takes a 60-second lease on the blob `ci-lock/apply` in the backend's storage
  account (creating it if missing), writes `holder=<ci_run>` and `since=<time>` into its metadata,
  renews it every 15 s, and releases it after the leftovers check. `--wait-lock-minutes N` (default
  0, one try) is how long to wait for it; a run that cannot take it ends not tested. A run that
  loses it (no successful renewal for 45 s) stops Terraform, destroys, and ends not tested. The
  deployer needs Storage Blob Data Contributor on the `ci-lock` container. The lock keeps honest
  runs apart; the deployer can break it, so nothing trusts it to say what is live.
- **State access:** the script always sets `use_azuread_auth = true` on the backend, so Terraform
  reads and writes the state blob as the deployer under Azure RBAC, never with the storage account's
  access key. The deployer needs Storage Blob Data Contributor on the state container (and on
  `ci-lock`), and no `listKeys` on the account: an account key would give full control of every
  container in it.
- **Presets:** `ci/presets/<name>` holds a named step list, one `--step` value per line, which
  workflows pass instead of free-form steps. A `#` starts a comment. `basic`, which every pull
  request runs, starts with 3 nodes and deletion protection and resizes the NeuralSearch VM; `topology` starts the same
  way and is the full sequence below; `default` has no steps, so its cluster has the one node of the
  inputs and its run ends after the tag edit with the destroy and the leftovers check.
- **The start of the cluster:** `--step start-nodes=N`, which must come first, is part of the create
  and no change after it. The cluster is created with N nodes (3-24) in place of the inputs'
  `node_count`, a made-up `cluster_fqdn` (left out when the inputs ask for no floating IPs), and
  `node_tags` for the tag `ci_window`. After the create the script checks that each node VM has its own
  value, and that every NIC, disk and the NeuralSearch VM has the shared one. The count is in the
  preset, so it belongs to the commit under test: a branch with an older preset starts as it always did.
- **Deletion protection:** `--step deletion-protection`, first or right after `start-nodes=N`, creates the
  cluster with `deletion_protection = true`, whatever the inputs say. `basic` and `topology` have it,
  `default` does not. The provider then puts a `CanNotDelete` lock on each node VM, each storage account
  and the NeuralSearch VM. The script checks after the create and after every step that exactly these have
  one, so a node that a step adds must be locked too. `rotate-ssh-key` is the exception: a new key
  replaces the NeuralSearch VM, which the provider refuses while the VM is protected, so the script turns
  protection off before that step and on again after it. As its last change it applies
  `deletion_protection = false` and checks that no lock is left. The switch and the way back are in the
  same script on purpose: leave `deletion_protection` false in the inputs, because a commit with an older
  script would not turn it off.
- **When a run ends with protection on:** the provider refuses a destroy while the state says
  `deletion_protection = true`. After a failure, a signal or a time limit the script makes no apply,
  because on a half-made cluster that would first go on with the change that failed. It deletes the locks
  on this run's own VMs and storage accounts, with 3 minutes of tries, and the destroy's refresh then
  finds protection off. When that refresh can't read the locks, it keeps the old value and the destroy is
  refused. The script then writes `false` into the state itself and destroys without a refresh. The
  provider removes each lock before it deletes the resource, so this works with locks still there.
  `locks.stderr` and `locks.txt` in the log directory have the details.
- **vCPUs of a preset:** the Azure test keeps a fixed number of node vCPUs free for a run: 24 for
  `basic` (3 nodes of 8) and 48 for `topology`. A replacement or a new node size builds all new nodes
  before the old ones go, so both count. `tests/test-presets.sh` adds this up for every step. The
  Azure test refuses a `basic` that has `start-nodes` with more than 3 nodes, or with a step that adds
  or replaces nodes.
- **Safety:**
  - Inputs are validated before any login, and the resource group names stay off stdout.
  - Variable files that come with the ref are removed, and tool configuration stays in a private
    temporary directory, removed on any exit.
  - The script is read whole before it runs, so editing it mid-run changes nothing.
  - A run that stops before its last step reports not tested, never pass.
- **Cancelling:** once cleanup starts, the script ignores INT, TERM, HUP and PIPE and runs the
  destroy in its own session, so a signal sent to the job's process group does not reach it. A
  runner that kills the whole process tree (GitHub does, about 10 s after a cancel) still cuts the
  destroy short; the scheduled sweep catches that. In a workflow, mark the job and the step that
  runs the script `always()` so a cancel does not signal it, and stop it at a deadline with
  `timeout --preserve-status --signal=INT`: the script then destroys and its exit code comes through.
- **Optional steps** (every other `--step`, repeatable, run in order after the tag edit): each applies one
  change, re-plans (no changes allowed) and recounts the floating IPs.
  - `nodes=N`: change `node_count` in place, a scale up or down.
  - `zones=1,2,3`: change `availability_zones`, which the provider always does as a full
    replacement.
  - `nodes=N,zones=Z`: both in one apply, one replacement.
  - `replace`: the wrapper's replace trigger.
  - `rotate-ssh-key`: point `ssh_public_key_id` at `$LP_ROTATE_SSH_KEY_ID`; fails if any node VM is
    replaced. The deployer needs Reader on the new key first. With `deletion-protection` and
    NeuralSearch it takes three applies: protection off, the new key, protection on.
  - `vm-type=S`: change `vm_type` to another L-series size, which the provider does as a full
    replacement; fails unless every node VM is a new one of that size and the
    NeuralSearch VM, if there is one, is untouched.
  - `ns-vm-type=S`: change `ns_vm_type` to another D-series size; fails unless the NeuralSearch
    appliance is still the same VM, in that size, and no node VM changed. Skipped when the inputs leave `ns_provision` off.
  - `node-tags`: set `node_tags` for the tag `ci_window` (to other values than `start-nodes` did), and give the same tag a shared value in
    `tags`; fails unless each node VM has its own value, every NIC, disk and the NeuralSearch VM
    has the shared one, and no node VM was replaced. The NeuralSearch OS disk is only listed: the
    provider does not update its tags yet. It fails on fewer than 3 nodes. It needs no rights beyond the tag edit's.
  - `hold=M`: apply nothing; keep the cluster up for M minutes (1-60), counting the floating IPs
    every 30 s, and fail if any count falls short. An admin changes the grants meanwhile, for
    example moving the deployment onto a shared role set, and the later steps run under the new
    grants.
  - `float-reattach`: delete one floating IP from a node NIC and require Qumulo Core to put it back
    within 20 minutes. The plain count only proves the node identity's rights when the floating IPs
    were first attached; this proves them now.

  Moving a running deployment between role sets (the least-privilege module's
  `role_definitions`): start the run with `--step hold=20 --step hold=20 --step float-reattach`,
  apply the move during the first hold and the move back during the second. Every later step runs
  as the deployer under the new grants, so a gap in its rights fails the hold or the destroy.
  Both sets must have existed for at least 30 minutes: Azure can take that long to honour
  assignments to a newly created role, and the move deletes the old assignments straight away.
  Moving to the module's own roles creates them in the same apply, so that move always shows a
  gap; test it only to measure one.
  Run this when the module's roles or assignments change, not on every run; the plan check below
  runs every time.

  The full topology sequence (`ci/presets/topology`) covers replacement in both directions, scale down,
  a larger node size and scale up:

  ```
  --step start-nodes=3 --step deletion-protection --step rotate-ssh-key --step node-tags --step zones=1,2,3 --step zones=1 \
    --step nodes=1 --step vm-type=Standard_L16s_v4 --step nodes=3
  ```

  | Step | Cluster after it | Most node vCPUs during it |
  |---|---|---|
  | `start-nodes=3` | 3 nodes of 8 vCPUs in one zone | 24 |
  | `rotate-ssh-key` | the same nodes with the new key | 24 |
  | `node-tags` | the same nodes with new tag values | 24 |
  | `zones=1,2,3` | 3 new nodes across zones | 48 |
  | `zones=1` | 3 new nodes in one zone | 48 |
  | `nodes=1` | 1 node (scale down) | 24 |
  | `vm-type=Standard_L16s_v4` | 1 new node of 16 vCPUs | 24 |
  | `nodes=3` | 3 nodes of 16 vCPUs (scale up) | 48 |

  The scale up comes last on purpose: a resize of 3 nodes would need 72 vCPUs. The cross-zone step needs
  VM capacity in every zone used.
- **Floating IPs:** after create and after every step, the floating IPs attached to the node NICs
  (non-primary IP configurations) must equal `floating_ip_count` (the wrapper's default, 3, when the inputs leave it out). Qumulo
  Core moves them at run time using the node identity, so a missing Cluster Node grant shows up here,
  not in Terraform's logs.
- **Private endpoints and DNS:** when `LP_TFVARS` turns on `create_storage_private_endpoint`,
  `create_keyvault_private_endpoint` or `create_appconfig_private_endpoint`, the script checks after the
  create, after the tag edit and after every step that changes the cluster, and prints one `private-dns`
  line each time. With all three off it checks nothing and prints nothing.
  A commit whose `lifecycle.sh` has no `check_private_dns` can't be tested with endpoints: its floating-IP
  count stops at the network interface of an endpoint.
  - Every storage account of the run, its vault and its store has exactly one endpoint, as switched on,
    and the connection is `Approved`.
  - Where the provider writes the DNS record (`private_link_keyvault_dns_zone_id`,
    `private_link_appconfig_dns_zone_id`), the endpoint has a DNS zone group in state `Succeeded` for that zone.
  - The name of each endpoint resolves on the runner to the endpoint's private address and nothing else.
    So every service with an endpoint needs its zone in the inputs. With `--auth oidc` the runner isn't on
    the virtual network, so names are not checked, and the line says so.

  Azure's lists lag and a read can fail, so those are tried for 2 minutes. Names get 10 minutes in all,
  because a record and a zone link take time to work and the runner can hold an earlier answer. A read that
  still fails, or that shows nothing, fails the check. `private-dns.txt` in the log directory has each try with
  its time, `private-dns.stderr` the errors.

  After the destroy, the private DNS zones named in `LP_TFVARS` must hold no record but the `SOA` and no
  virtual network link but `ci-prelink`. The Azure test makes that link itself before the run, because a zone
  the provider writes to must be linked already. A zone the wrapper writes to must not be: it makes
  its own link, and Azure allows one for each zone and network. The zones must be the run's own, since anything
  else in them counts as left behind.
- **Leftovers check:** after the destroy, anything in the run's resource groups that carries its
  `ci_run` tag or its deployment name was left behind. Azure's resource list lags behind deletes, so
  while it shows something the script lists again every 30 s, for about 3 minutes over all the
  groups; what the last listing shows is a leak. A listing that fails is `UNKNOWN`, also a leak;
  `leftovers.tsv` then holds what the listing before it showed, if anything. The DNS zones share the 3
  minutes; a listing of a zone that fails is made again until they are over.
- **Exit codes:** `0` pass, `1` fail, `3` not tested, `4` something was left behind, or the
  leftovers check could not run.
- **Nexus:** a plan that fails with `Could not contact Nexus` is made once more after 30 s, and the
  second result counts. So is a create that fails with a server error of Nexus (HTTP 5xx) while it
  registers the cluster, after 60 s, when the provider says that nothing was changed. The logs of a
  second try are `nexus-retry-<name>` in the log directory; stdout shows only the final result.
- **Logs are private:** the log directory holds subscription, tenant and resource IDs and request
  detail. Never upload it from a public repository; publish only stdout.
- **Stdout:** every line has the shape `printf '%-14s %s'` of a label and a status (the label padded
  to 14 columns, one space, the status), except the `RESULT` lines. This is the complete list; a
  public log filter may pass exactly these and withhold anything else, so a change here is a change
  to that filter. `<n>` is a decimal number; `<step>` is a `--step` value with `=` and `,` turned
  into `-` (for example `nodes-3-zones-1-2-3`), and `start-nodes=N` and `deletion-protection` print no such line; `<hex12>` is the first 12 hex digits of the commit.

  | label | status |
  |---|---|
  | `login` | `ok`, `FAILED` |
  | `checkout` | `<hex12>`, `FAILED (not a commit on the wrapper's branches or tags)`, `FAILED (not on main and not tagged)` |
  | `lock` | `ok`, `FAILED (not had within <n> min)`, `LOST (no renewal for 45 s; stopping and destroying)` |
  | `init` | `ok`, `FAILED` |
  | `plan` | `ok`, `FAILED`, `FAILED (state locked)` |
  | `apply` | `ok`, `FAILED` |
  | `floats` | `ok (<n> attached after create)`, `ok (<n> attached after <step>)`, `FAILED after create (<n> attached, want <n>)`, `FAILED after <step> (<n> attached, want <n>)`, with `error` in place of the first `<n>` when the count could not be read |
  | `private-dns` | with a `create_*_private_endpoint` on: `ok (<n> endpoints approved, names resolve to them, after create)`, with `--auth oidc` `ok (<n> endpoints approved, names not checked, after create)`; `FAILED after create (could not be read; see private-dns.txt)`, `FAILED after create (an endpoint is missing or not approved; see private-dns.txt)`, `FAILED after create (a DNS zone group is missing or not ready; see private-dns.txt)`, `FAILED after create (a name does not resolve to its endpoint; see private-dns.txt)`; the same with `tag-edit` or `<step>` for `create` |
  | `network-access` | only with `--auth msi`: `ok (reachable from outside allow_cidrs, as documented)`, `FAILED (no connection)`, `FAILED (the runner is inside allow_cidrs)`, `FAILED (could not be read)` |
  | `apply-watch` | `ok`, `FAILED (no VM or provisioner line)` |
  | `boot-logs` | `ok (<n> node VMs)`, `FAILED (see boot-logs.stderr)` |
  | `provisioner-log` | `ok`, `ok (after <n> s, try <n>)`, `FAILED (see provisioner-log.stderr)`, after 10 minutes of tries |
  | `replan` | `ok (no changes)`, `FAILED (changes after a fresh apply)`, `FAILED`, `FAILED after <step>` |
  | `tag-edit` | `ok`, `FAILED` |
  | `<step>` | `ok`, `FAILED`, and for `ns-vm-type=S` also `skipped (NeuralSearch is off)` |
  | `resize` | `ok (<n> node VMs replaced, all <size>)`, `ok (same VM, now <size>)`, `FAILED (see resize-vms.txt)` |
  | `search-vm` | `ok (untouched by <step>)`, `FAILED (see resize-vms.txt)` |
  | `rotation` | `ok (no node replaced: <n> VMs unchanged)`, `FAILED (node VMs changed or could not be listed)` |
  | `node-tags-check` | after the create with `start-nodes=N`, and after the step `node-tags`: `ok (<n> node VMs, one value each)`, `FAILED (node VMs changed or could not be listed)` (the step only), `FAILED (needs at least 3 nodes)` (the step only), `FAILED (tags could not be read)`, `FAILED (node values, see node-tags.txt)`, `FAILED (shared value, see node-tags.txt)` |
  | `protection` | with `deletion-protection`: `ok (<n> node VMs, <n> storage accounts, <n> NeuralSearch VMs locked after create)`, `FAILED after create (see locks.txt)`, the same two with `<step>` for `create`; after protection was turned off `ok (no locks left)`, `FAILED (locks left or not readable, see locks.txt)`; `FAILED (could not be turned on again after rotate-ssh-key)` |
  | `protection-off` | with `deletion-protection`: `ok`, `FAILED` for the apply that turns it off; `ok (no locks left before the destroy)`, `not complete (see locks.stderr)` when the script deleted the locks itself |
  | `hold` | `ok (<n> min, <n> floating IPs throughout)`, `FAILED (lowest count <n>, <n> failed reads; see hold.log)` |
  | `float-reattach` | `ok (put back after <n> s)`, `skipped (no floating IPs)`, `FAILED (no floating IP found on this run's node NICs)`, `FAILED (could not delete a floating IP; see float-reattach.log)`, `FAILED (not put back within 20 min; <n> attached)` (or `error attached`) |
  | `destroy` | `ok`, `ok (retried without refresh)`, `FAILED` |
  | `leftovers` | `none in the deployment group`, `FOUND <n> in the deployment group (see leftovers.tsv)`, `UNKNOWN in the deployment group (listing failed)`, and the same three with `storage` or `search` for `deployment`; with private endpoints also `none in the DNS zones`, `FOUND <n> in the DNS zones (see leftovers.tsv)`, `UNKNOWN in the DNS zones (listing failed)` |

  Then one or two of `RESULT pass`, `RESULT fail`, `RESULT not-tested`, `RESULT leak` (`leak`
  follows the other when something was left behind). Errors in the arguments or inputs go to
  stderr (`lifecycle: ...`), never stdout.

## `terraform-tests.sh`

Runs `terraform init`, `validate` and `test` for the root module and for `tools/least-privilege`,
with the `terraform` on the PATH. It needs no Azure access and no credentials, because the tests mock
every provider. `.github/workflows/terraform-tests.yml` runs it on every pull request and on `main`,
on the lowest Terraform version that `versions.tf` allows and on newer ones. `--minimum` prints that
lowest version, and fails when the modules do not agree on it.

It also runs `tools/upgrade/tests/tests-variables.sh current`, which fails when a variable changed in
`variables.tf` without an entry in `tools/upgrade/variable-changes.json`, the list that the upgrade
scripts read. List each change under `"unreleased"`, the last entry; the failure prints the lines to
add. For a release, in the last commit before you tag it, rename `"unreleased"` to the release's tag
and write the checksums of its files, from a clean checkout with LF line endings:

```bash
git ls-files -z ':!ci' ':!tools/upgrade' | xargs -0 sha256sum >tools/upgrade/releases/<tag>.sha256
```

The next change to a variable adds a new `"unreleased"` entry at the end.

## `assignment-replacements.sh`

`assignment-replacements.sh PLAN_JSON` fails when a plan replaces a role assignment delete-first.
Azure can leave the principal without working rights for up to about 25 minutes after its
assignment is deleted and recreated at the same scope, even though the new one exists at once. A
replaced assignment must be planned create-then-delete (`create_before_destroy`).

It also fails when an assignment is deleted at one address and created at another with the same
scope and principal (a renamed resource or `for_each` key without a `moved` block), because
Terraform does not order the two.

Give it `terraform show -json` of each least-privilege plan that may replace assignments: the
upgrade from the last release, and the move to and from a shared role set. It needs a plan;
state JSON is refused. Stdout masks `for_each` keys.

## `tripwire/scan.sh`

Scans the Terraform logs for refused Azure calls, using a fixed-string match against
`tripwire/azure-patterns.txt`: management-plane refusals, plus data-plane (storage, Key Vault),
Microsoft Graph and Azure Policy ones. Most least-privilege gaps are only warnings to Terraform, so
any hit fails the run, even when Terraform succeeded.

```
ci/tripwire/scan.sh -m <log dir>/MANIFEST.sha256
```

With `-m` it checks every listed log against its digest first and scans only the `*.tf.log` and
`*.stderr` files the manifest lists, never whatever else is in the directory. It does not scan the
script's own logs (`az-login.log`, `hold.log`, `float-reattach.log`); a refusal there fails the
step that made the call instead.

- **Exit codes:** `0` clean, `1` refused calls found, `2` unreadable input, a digest mismatch, every
  input empty, or no patterns.
- **Output:** stdout carries only counts and the refused actions that look like Azure operation
  names (anything else is counted, not printed), so it is safe for a public log. The complete list
  of stdout lines:
  - `tripwire: clean (<n> non-empty of <n> files scanned)`
  - `tripwire: <n> refused-call line(s); Azure operations refused:`
  - one line per refused action: spaces, a count, a space, then either an operation name matching
    `^[A-Za-z][A-Za-z0-9]*(\.[A-Za-z0-9]+)+(/[A-Za-z0-9._-]+)+$` (at most 200 characters) or
    `(text withheld: not an Azure operation name)`
  - `  (no action named in the matching lines, e.g. a data-plane, Graph or policy refusal; read the hits file)`
  - `tripwire: scrubbed lines in the hits file (do not upload from a public repository)`

  Errors (exit 2) go to stderr. The matching
  lines go to a new mode-0600 file under `RUNNER_TEMP` (or `-o`; one is required); never upload
  that file from a public repository.
- **Logging is required:** run Terraform with `TF_LOG_PROVIDER=INFO`. Refused calls do not reach
  the Azure Activity Log, so the provider log is the only record.

## `tests/test-nexus-retry.sh`

Tests for the second try of a plan or a create when Nexus did not answer, with fakes of every tool:

```
ci/tests/test-nexus-retry.sh
```

## `tests/test-network-access.sh`

Offline tests of the check that runs after the create: the runner, which is on the cluster's virtual
network and outside `allow_cidrs`, can connect to a node, as the README says.

```sh
ci/tests/test-network-access.sh
```

## `tests/test-tool-rights.sh`

Tests the `apply-watch`, `boot-logs`, and `provisioner-log` checks, with fakes of every tool:

```
ci/tests/test-tool-rights.sh
```

## `tests/test-node-tags.sh`

Tests the `node-tags` step and `start-nodes`, with fakes of every tool:

```
ci/tests/test-node-tags.sh
```

## `tests/test-protection.sh`

Tests `deletion-protection`, with fakes of every tool that act as the provider's source says: a run that
passes, and runs that fail or are interrupted at each apply. Every case must end with the cluster and its
locks gone:

```
ci/tests/test-protection.sh
```

## `tests/test-private-dns.sh`

Tests the `private-dns` check and the leftovers check of the DNS zones, with fakes of every tool and of the
resolver. It takes a minute or more:

```
ci/tests/test-private-dns.sh
```

## `tests/test-presets.sh`

Checks that `lifecycle.sh` accepts every line of `ci/presets/`, and that no step of a preset has more node
vCPUs at once than the Azure test keeps free:

```
ci/tests/test-presets.sh
```

## `tests/test-leftovers.sh`

Tests `lifecycle.sh`'s leftovers check with no cloud access: it runs the whole script with fake `az`,
`git` and `terraform` commands and a fake clock on `PATH`, and scripts what each listing answers.

```
ci/tests/test-leftovers.sh
```

Needs only bash, coreutils, grep, sed, awk, pkill, curl and jq. Prints a pass/fail count; exits 1 on
any failure.

## `tests/test-wait-for-private-endpoints.sh`

Tests `hooks/wait-for-private-endpoints.sh` with no cloud access. Each case builds a script shaped
like the provider's provisioner boot script (the variables it sets above the pre_run hook point,
optionally an earlier chained hook, then the hook text with carriage returns stripped) and runs it
under `bash -xe` and again under `bash -xeu -o pipefail`. Fake `getent` and `sleep` commands on
`PATH` script the DNS answers per wait round and end a run that keeps waiting. It also runs
`bash -n` and `tools/validate-hooks.sh` on the hook and on the shipped provisioner chain.

```
ci/tests/test-wait-for-private-endpoints.sh
```

Needs only bash, coreutils, grep, sed and awk. Prints a pass/fail count; exits 1 on any failure.

## Azure tests: `azure-watch.sh` and the workflows

Three workflows test a commit on Azure. All use the job of `azure.yml`, so there is one copy of the code.

| Workflow | Starts | Tests | Result |
|---|---|---|---|
| `azure.yml` | pull request that is not a draft, push to `main`, by hand | the basic lifecycle | the check `azure / test` |
| `azure-topology.yml` | by hand on any branch | node count, zone and VM size changes, and the SSH key rotation; beside it, a deployment of one node without NeuralSearch and without optional steps | the commit status `azure / topology` |
| `azure-legacy-test.yml` | by hand on any branch, and by `azure-watch.yml` on `main` | the legacy migration: a cluster of the legacy module moves to this wrapper with `tools/upgrade`, and the wrapper then changes it | the commit status `azure / legacy` |

- **Start topology by hand:** `gh workflow run azure-topology.yml --ref <branch> [-f provider_version=X.Y.Z]`.
  Without a version it takes the newest provider release. The branch must contain the workflow.
- **One at a time:** a second topology run waits for the first. GitHub keeps one waiting run: starting a
  third cancels the one that waits.
- **Two parts side by side:** the jobs `topology` and `default_deploy` call `azure.yml` with the presets
  `topology` and `default`. Each starts a private run of its own, waits for a place by itself, and cleans up
  after itself. When one part ends early, the other goes on: a part that a newer push replaced, or whose role
  change waits for approval, fails and does not cancel the run, as `azure / test` does. "Re-run failed jobs"
  repeats the part that failed.
- **The status** is one for both parts. It is `success` only when both passed. `failure` means that the tested
  code failed in one of them, and `error` that none failed and at least one was not tested or was cancelled.
  The text names the part that decided and says in a word how the other ended, for example
  `default deploy: failure: apply FAILED (private run 12); topology passed; provider 1.5.1`. It links the
  run, whose jobs show both results in full. A version that cannot be found fails the run and leaves the
  commit's status as it was.
- **For a gate that reads the status:** any writer can post a status of this name. Take only those that
  `github-actions[bot]` created.

`azure-watch.sh newest` finds the provider version, and `azure-watch.sh status` posts the commit status. The
head of the script describes both. The script needs bash, curl, and jq.

### The legacy migration test: `azure-legacy-test.yml`

- **Start it by hand:** `gh workflow run azure-legacy-test.yml --ref <branch> -f provider_version=X.Y.Z`. The
  version is required. On a pull request this is the only way: the test never starts there by itself. The branch
  must contain the workflow. A run takes about two hours and many vCPUs.
- **One at a time:** a second run waits for the first. GitHub keeps one waiting run: starting a third cancels
  the one that waits.
- **An older commit of `main`:** make a branch at it and start the test there.
- **The status** is `success` when the test passed, `failure` when the tested code failed or left something
  behind, and `error` when there is no result. These texts of an `error` need a person:

  | Text | Meaning |
  |---|---|
  | `launch failed (groups)` | The test group is not empty or cannot be read. It probably needs a sweep |
  | `launch failed (usage)` | Too little quota, or the quota cannot be read |
  | `launch failed (inputs)` | The test is switched off, the commit was refused, or a value is missing |
  | `<step> FAILED, resources left in the test group` | The test ended before it could test the wrapper, and its cleanup did not finish. The group needs a sweep |
  | `no result in time` | The private run goes on. Look at its result there |

- **What a `success` does not cover:** the step `grants`, which this test always skips.
- **For a release gate:** the status alone is not enough, because any writer can post one of this name. Follow
  its link and require all of these of the run:
  - its workflow path is `.github/workflows/azure-legacy-test.yml`
  - its event is `workflow_dispatch`
  - its `head_branch` is `main`
  - its `head_sha` is the release commit
  - its conclusion is `success`

  A run on a branch made at an older commit does not meet the third. So start the test for a release before the
  next merge. Don't make the status a required check of pull requests: every merge would wait for it.

### The schedule: `azure-watch.yml`

Once an hour `azure-watch.sh pass` starts at most one run on `main`. The first two rules start none while an
earlier run of `azure.yml` or `azure-topology.yml` is unfinished:

1. For a new provider release: `azure.yml` with that version, then `azure-topology.yml`. Each is started once
   for a release, also when it fails or is cancelled. Only the highest version listed counts as new: one that a
   higher release overtook before its start, or a later patch of an older line, is not tested. Start it by hand.
2. Between 22:00 and 03:00 US Pacific time: `azure-topology.yml` with the newest release. It is skipped when a
   topology run with that release began on `main` that evening, when one began on this commit that day, or
   when this commit already has a result with it. So a commit that failed is not tested again by itself: start
   it by hand, for example after an outage. One that ended without a test is tried again the next evening.
   A `failure` counts as a result even when the other part was not tested, which its text then says: "Re-run
   failed jobs" runs both again. A topology run that ended during the day because a role change waited for
   approval counts as begun on this commit that day: re-run it once the change is approved, or it is tried
   again a day later.

   It is also skipped when only documentation changed since the last commit on `main` that passed or failed
   with that release. So a merge of documentation costs no test, and does not repeat one that failed. The log
   of the pass names that commit. A `failure` whose other part was not tested does not count here: the test
   runs, unless an earlier commit has a result of both parts and only documentation changed since. When the
   changes cannot be read in full, the test runs: for example when `main` was rewritten, or when 300 files or
   more changed. What counts as documentation is the rule of the step `docs` in `azure.yml`. `azure-watch.sh`
   holds a copy of it: change both together. This does not apply to a new provider release or to a start by
   hand.
3. When the first two start nothing, or GitHub refuses their start: `azure-legacy-test.yml` with the newest
   release whose files are there, while the repository variable `AZURE_LEGACY_AUTO` is `on` and no run of this
   workflow is unfinished on any branch. It runs beside the other two. It starts:
   - for a new provider release;
   - after a change of `tools/upgrade` since the last commit on `main` that passed or failed with that release.
     Documentation and `tools/upgrade/tests` do not count. When the changes are not certain, for example because
     `main` was rewritten or 300 files or more changed, it starts;
   - again after a run without a result: at once when `tools/upgrade` changed since, otherwise 24 hours after
     that run began. After two such runs in a row a person starts the next. A commit that passed or failed
     keeps that result when a later run on it ends without one, so it is not tested again by itself.

   A failure counts as a result. So a fix outside `tools/upgrade` after a failure is not tested by itself: start
   the test by hand.

After three runs of a workflow on `main` in 24 hours, whoever started them, it starts no more of that
workflow. GitHub can start a scheduled run late or leave one out; the next pass then does the work.

It also keeps the issue "Azure tests failed on main". Pushes to `main` count for it, and so do runs started
by hand there:

- When the newest run of one of the three workflows fails, it opens the issue, or adds a comment to the open one.
- A cancelled run for a named provider version is reported too, when that version has no other result: it is
  not started again. Re-run it, for example once a role change is approved. (A topology run that waits for
  that approval fails, and is reported as a failed one.) A cancelled legacy run is reported when that version has
  no other result on the same commit; the watch may start that test again.
- A legacy run without a result is reported as a failed one.
- It closes the issue when the newest run of each has passed, and not while that run is being run again, nor when
  the runs of the legacy test cannot be read. A workflow without a run on `main` does not count.
- A push that changed only documentation does not count, nor does a run with an older provider version than one
  already tested.

- **To stop it:** disable the workflow `azure-watch` on the Actions page. To stop only the legacy test's starts,
  unset the repository variable `AZURE_LEGACY_AUTO`.
- **To run a pass now:** `gh workflow run azure-watch.yml --ref main`.
- **After 60 days without activity in the repository** GitHub disables the schedule. Enable it again on the
  Actions page.
