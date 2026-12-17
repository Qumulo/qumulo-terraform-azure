# CI scripts

Scripts for testing the wrapper's least-privilege path: deploy a real cluster as the deployer
identity that `tools/least-privilege` creates, holding only those grants, and fail on any call Azure
refuses. Workflows call these scripts from the default branch, never from the ref under test.

## `lifecycle.sh`

Runs one cluster lifecycle as the deployer:

1. plan and create
2. re-plan, which must show no changes
3. a tag edit
4. destroy
5. a leftovers check

Each Terraform command writes its provider log and stderr to a log directory for the tripwire.

- **Login:** `--auth msi` (a runner VM with the deployer identity attached, as customers run it) or
  `--auth oidc` (GitHub OIDC; needs `id-token: write`).
- **Inputs:** run it under `env -i` with only `LP_TFVARS`, `LP_BACKEND` and the deployer's `ARM_*`
  IDs. The header documents every argument.
- **Safety:**
  - Inputs are validated, and the ref under test must be a full commit hash.
  - Variable files that come with the ref are removed, and tool configuration stays in a private
    temporary directory.
  - Once cleanup starts, interrupts are ignored, so a cancel cannot cut the destroy short.
- **Optional steps** (`--step`, repeatable, run in order after the tag edit): each applies one
  change, re-plans (no changes allowed) and recounts the floating IPs.
  - `nodes=N`: change `node_count` in place, a scale up or down.
  - `zones=1,2,3`: change `availability_zones`, which the provider always does as a full
    replacement.
  - `nodes=N,zones=Z`: both in one apply, one replacement.
  - `replace`: the wrapper's replace trigger.
  - `rotate-ssh-key`: point `ssh_public_key_id` at `$LP_ROTATE_SSH_KEY_ID`; fails if any node VM is
    replaced. The deployer needs Reader on the new key first.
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

  The full topology sequence, which covers scale up, scale down and replacement in both directions:

  ```
  --step nodes=3 --step rotate-ssh-key --step zones=1,2,3 --step zones=1 --step nodes=1
  ```

  That is 1 node in one zone → 3 nodes (scale up) → key rotation in place → 3 nodes across zones
  (replacement) → 3 nodes in one zone (replacement) → 1 node (scale down). The cross-zone step needs VM capacity in every zone
  used.
- **Floating IPs:** after create and after every step, the floating IPs attached to the node NICs
  (non-primary IP configurations) must equal `floating_ip_count` (the wrapper's default, 3, when the inputs leave it out). Qumulo
  Core moves them at run time using the node identity, so a missing Cluster Node grant shows up here,
  not in Terraform's logs.
- **Exit codes:** `0` pass, `1` fail, `3` not tested, `4` something was left behind.

## `assignment-replacements.sh`

`assignment-replacements.sh PLAN_JSON` fails when a plan replaces a role assignment delete-first.
Azure can leave the principal without working rights for up to about 25 minutes after its
assignment is deleted and recreated at the same scope, even though the new one exists at once. A
replaced assignment must be planned create-then-delete (`create_before_destroy`).

Give it `terraform show -json` of each least-privilege plan that may replace assignments: the
upgrade from the last release, and the move to and from a shared role set. It needs a plan, not
an apply.

## `tripwire/scan.sh`

Scans the logs for refused Azure calls, using a fixed-string match against
`tripwire/azure-patterns.txt`. Most least-privilege gaps are only warnings to Terraform, so any hit
fails the run, even when Terraform succeeded.

```
ci/tripwire/scan.sh <log dir>/*.tf.log <log dir>/*.stderr
```

- **Exit codes:** `0` clean, `1` refused calls found, `2` unreadable input, every input empty, or no
  patterns.
- **Output:** stdout lists only the refused Azure actions, so it is safe for a public log. The
  matching lines go to a mode-0600 file under `RUNNER_TEMP`; never upload that file from a public
  repository.
- **Logging is required:** run Terraform with `TF_LOG_PROVIDER=INFO`. Refused calls do not reach
  the Azure Activity Log, so the provider log is the only record.
