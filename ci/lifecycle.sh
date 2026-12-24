#!/usr/bin/env bash
# Least-privilege lifecycle test for the Azure wrapper: deploy one cluster as the deployer, re-plan,
# edit tags, destroy, and check nothing is left. The same script serves every lane (managed identity
# on a runner VM, or GitHub OIDC). Workflows run the copy in the commit under test, like the rest of
# that commit's code: see the known limit below.
#
# Run under env -i with only what it needs, so no operator login or profile leaks in:
#
#   env -i PATH=/usr/local/bin:/usr/bin:/bin \
#     [RUNNER_TRACKING_ID=...]  pass it through on Actions runners, so the runner can still find and
#                               stop this script's processes when the job ends (not a secret)
#     [TMPDIR=...]              where the private work directory goes (default /tmp)
#     LP_TFVARS="..."     layer 1's runner_tfvars output (no secrets: the password is a vault reference).
#                         To test encryption with your own key, it sets key_vault_key_id,
#                         disk_encryption_set_id and storage_encryption_identity_id. The deployer then
#                         also needs Microsoft.Authorization/roleAssignments/read on the key's vault,
#                         for the check after the destroy only: tools/least-privilege does not grant it
#     LP_BACKEND="..."    layer 1's runs_backend_hcl output: storage_account_name, container_name and
#                         resource_group_name only (use_azuread_auth = true is accepted and ignored);
#                         any other setting is refused. The script always sets use_azuread_auth, so
#                         the state is read and written as the deployer, never with an account key:
#                         the deployer needs Storage Blob Data Contributor on the state container and
#                         no listKeys on the account
#     ARM_CLIENT_ID=... ARM_TENANT_ID=... ARM_SUBSCRIPTION_ID=...      the deployer
#     [OIDC lane only] ACTIONS_ID_TOKEN_REQUEST_URL=... ACTIONS_ID_TOKEN_REQUEST_TOKEN=...
#     [rotate-ssh-key only] LP_ROTATE_SSH_KEY_ID=...
#     bash lifecycle.sh --auth msi|oidc --ref <40-hex commit> --run-id <n> --attempt <n> \
#                       --log-dir <new dir> --owner <tag value> [--provider-version X.Y.Z] [--repo <url>]
#                       [--require-merged] [--wait-lock-minutes N] [--step <change>]...
#   --require-merged      the commit must be on main or carry a tag (for main and release runs; a pull
#                         request head is on a branch only)
#   --wait-lock-minutes N how long to wait for the apply lock (0-360, default 0: one try)
#   The named step lists in ci/presets/ (one --step value per line) are what workflows pass.
#   Two values are no steps but say how the cluster starts. They must come first, in this order:
#     start-nodes=N    create the cluster with N nodes (3-24) in place of the inputs' node_count, with a
#                      made-up cluster_fqdn and, for every node VM, its own value of one tag
#                      (node_tags). Checked after the create. Without it the inputs decide.
#     deletion-protection
#                      create the cluster with deletion_protection on, whatever the inputs say. The
#                      locks are checked after the create and after every step. A short apply turns it
#                      off just before the destroy. A run that ends earlier deletes its locks itself.
#   Each other --step applies one change after the tag edit, in order, and re-plans after it:
#     nodes=N          node_count N (1 or 3-24): a scale, or part of a replacement with zones=
#     zones=1,2,3      availability_zones (a full replacement)
#     nodes=N,zones=Z  both in one apply (one replacement)
#     replace          the wrapper's replace trigger (rebuild every node)
#     rotate-ssh-key   set ssh_public_key_id to $LP_ROTATE_SSH_KEY_ID (an Azure SSH key resource);
#                      must update in place: fails if any node VM is replaced
#     vm-type=S        vm_type S, an L-series size (a full replacement); fails unless every node VM is
#                      a new one of that size and the NeuralSearch VM, if any, is untouched
#     ns-vm-type=S     ns_vm_type S, a D-series size; fails unless the NeuralSearch VM is the same VM
#                      in that size and no node VM changed. Skipped, and said so, when the inputs leave ns_provision off
#     node-tags        give every node VM its own value of one tag (node_tags) and every other resource
#                      a shared value; fails unless Azure shows exactly that and no node VM was replaced
#                      (needs at least 3 nodes)
#     hold=M           keep the cluster up M minutes (1-60), counting floating IPs every 30 s; fails
#                      if any count falls short. An admin can change the grants meanwhile (e.g. move
#                      the deployment onto shared role definitions) and the later steps run under them
#     float-reattach   delete one floating IP from a node NIC and require qfsd to put it back within
#                      20 minutes: proves the node identity's Cluster Node rights now, not just at create
#   After create and after every step, the floating IPs attached to the node NICs are counted and
#   must equal floating_ip_count: qfsd moves them with the node identity at run time, so a missing
#   Cluster Node grant shows up there, not in Terraform's logs.
#   When LP_TFVARS turns on a create_*_private_endpoint, the endpoints and their DNS are checked after
#   the create, the tag edit and every step, and the DNS zones in LP_TFVARS must be empty at the end.
#
# The lane (m for msi, o for oidc) is part of the deployment name, the ci_run tag and the state key,
# so runs never share names, tags or state. They do share the fixed resource group, which takes one
# deployment at a time: the apply lock. Before init the script takes a 60-second lease on the blob
# ci-lock/apply in the backend's storage account (creating the blob if it is missing), writes
# holder=<ci_run> and since=<time> into its metadata, renews it every 15 s, and releases it after the
# leftovers check. A run that cannot take it within --wait-lock-minutes ends not tested. A run that
# loses it (no successful renewal for 45 s) stops Terraform, destroys, and ends not tested. The lock
# keeps honest runs apart; the deployer can break it, so nothing trusts it to say what is live.
#
# Afterwards the caller runs the tripwire on the log directory's manifest:
#   ci/tripwire/scan.sh -m <log dir>/MANIFEST.sha256 -o <private file>
# It checks each log against the digest taken the moment its step ended, then scans it; a hit fails
# the run even when this script passed.
#
# Stdout: one line per step and final RESULT lines, with generic labels only (no resource group,
# NIC or IP configuration names). ci/README.md lists every line it can print; public log filters are
# built from that list, so a new label or word must be added there. Everything else goes to the log directory, which is private:
# never upload it from a public repository.
# Exit: 0 pass; 1 fail (the wrapper or its grants); 3 not tested (setup, infrastructure, or the
# script stopped before its last step); 4 leak (something was left behind, or the check could not
# run; reported over any other result).
#
# Cancelling: once cleanup starts, the script ignores INT, TERM, HUP and PIPE, and runs the destroy
# in its own session, so a signal sent to the job's process group does not reach it. A runner that
# kills the whole process tree (GitHub kills it about 10 s after a cancel) still cuts the destroy
# short, as does any SIGKILL; the scheduled sweep is what catches that case.
#
# Known limit: the wrapper code under test runs as the same user, with the deployer's rights. It can
# read and write everything this script can: the work directory (az's token cache, the OIDC token
# file), the log directory and its manifest, and this script's environment. In the oidc lane az's
# login also puts the short-lived federated token on its command line. The script defeats accidents,
# not a determined attacker, and the commit under test could just as well change this script. Trust
# comes from who can push: run only commits on the wrapper's own branches and tags (members with write
# access, never forks), each job on a fresh runner. The script checks only that the commit is on one
# of those branches or tags (and, with --require-merged, on main or tagged).
# shellcheck disable=SC2317,SC2329  # finish, early_cleanup and check_group run from traps
set -uo pipefail

# Everything is inside main, called on the script's last line, so bash has read the whole file before
# any of it runs: an edit to this file while it runs changes nothing.
main() {
repo="https://github.com/Qumulo/qumulo-terraform-azure.git"
auth="" ref="" run_id="" attempt="" log_dir="" owner="" provider_version="" require_merged=0 wait_lock=0
steps=() start_nodes="" protect=0

die() { echo "lifecycle: $*" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --auth) auth=${2-}; shift 2 || die "--auth needs a value" ;;
    --ref) ref=${2-}; shift 2 || die "--ref needs a value" ;;
    --run-id) run_id=${2-}; shift 2 || die "--run-id needs a value" ;;
    --attempt) attempt=${2-}; shift 2 || die "--attempt needs a value" ;;
    --log-dir) log_dir=${2-}; shift 2 || die "--log-dir needs a value" ;;
    --owner) owner=${2-}; shift 2 || die "--owner needs a value" ;;
    --provider-version) provider_version=${2-}; shift 2 || die "--provider-version needs a value" ;;
    --repo) repo=${2-}; shift 2 || die "--repo needs a value" ;;
    --require-merged) require_merged=1; shift ;;
    --wait-lock-minutes) wait_lock=${2-}; shift 2 || die "--wait-lock-minutes needs a value" ;;
    --step) steps+=("${2-}"); shift 2 || die "--step needs a value" ;;
    *) die "unknown argument $1" ;;
  esac
done

# Inputs are checked before anything runs. LP_TFVARS and LP_BACKEND are written into files as given;
# everything else that reaches a file or command is checked here first.
[[ "$auth" =~ ^(msi|oidc)$ ]] || die "--auth must be msi or oidc"
[[ "$ref" =~ ^[0-9a-f]{40}$ ]] || die "--ref must be a full 40-character commit hash"
[[ "$run_id" =~ ^[1-9][0-9]{0,15}$ ]] || die "--run-id must be a number without leading zeros"
[[ "$attempt" =~ ^[1-9][0-9]{0,2}$ ]] || die "--attempt must be a number without leading zeros"
[[ "$owner" =~ ^[a-z0-9._-]{1,64}$ ]] || die "--owner must be a lowercase tag value"
[ -z "$provider_version" ] || [[ "$provider_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--provider-version must be X.Y.Z"
# start-nodes and deletion-protection are part of the create, not steps: they are taken off the list here.
if [[ "${steps[0]:-}" == start-nodes=* ]]; then
  start_nodes=${steps[0]#*=}
  [[ "$start_nodes" =~ ^([3-9]|1[0-9]|2[0-4])$ ]] || die "--step start-nodes=N needs 3 to 24 nodes (got ${steps[0]})"
  steps=("${steps[@]:1}")
fi
if [ "${steps[0]:-}" = deletion-protection ]; then protect=1; steps=("${steps[@]:1}"); fi
for st in "${steps[@]}"; do
  [[ "$st" != start-nodes* ]] || die "--step start-nodes=N must come once, before every other step"
  [ "$st" != deletion-protection ] || die "--step deletion-protection must come once, first or right after start-nodes=N"
  [[ "$st" =~ ^(replace|rotate-ssh-key|node-tags|float-reattach|vm-type=Standard_L[0-9]{1,3}[a-z]{1,4}_v[0-9]|ns-vm-type=Standard_D[0-9]{1,3}[a-z]{1,4}_v[0-9]|hold=([1-9]|[1-5][0-9]|60)|nodes=(1|[3-9]|1[0-9]|2[0-4])|zones=[1-3](,[1-3]){0,2}|nodes=(1|[3-9]|1[0-9]|2[0-4]),zones=[1-3](,[1-3]){0,2})$ ]] \
    || die "--step must be replace, rotate-ssh-key, node-tags, hold=M, float-reattach, vm-type=S, ns-vm-type=S, nodes=N, zones=Z or nodes=N,zones=Z (got $st)"
  if [ "$st" = rotate-ssh-key ]; then
    [[ "${LP_ROTATE_SSH_KEY_ID:-}" =~ ^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/Microsoft\.Compute/sshPublicKeys/[A-Za-z0-9._-]+$ ]] \
      || die "--step rotate-ssh-key needs LP_ROTATE_SSH_KEY_ID set to an Azure SSH key resource ID"
  fi
done
[[ "$repo" =~ ^https://github\.com/Qumulo/qumulo-terraform-azure(\.git)?$ ]] || die "--repo must be the Azure wrapper"
[[ "$wait_lock" =~ ^(0|[1-9][0-9]{0,2})$ ]] && [ "$wait_lock" -le 360 ] || die "--wait-lock-minutes must be 0-360"
[ -n "$log_dir" ] || die "--log-dir is required"
[ -n "${LP_TFVARS:-}" ] || die "LP_TFVARS is empty"
[ -n "${LP_BACKEND:-}" ] || die "LP_BACKEND is empty"
# The script owns the backend's key and authentication; LP_BACKEND may only say where the state lives.
# use_azuread_auth = true is accepted (layer 1 may emit it) and dropped: the script always sets it.
if printf '%s\n' "$LP_BACKEND" | grep -v -E -q '^[[:space:]]*($|#|(storage_account_name|container_name|resource_group_name)[[:space:]]*=|use_azuread_auth[[:space:]]*=[[:space:]]*true[[:space:]]*$)'; then
  die "LP_BACKEND may set only storage_account_name, container_name and resource_group_name (and use_azuread_auth = true)"
fi
lock_account=$(printf '%s\n' "$LP_BACKEND" | sed -n 's/^[[:space:]]*storage_account_name[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
[[ "$lock_account" =~ ^[a-z0-9]{3,24}$ ]] || die "LP_BACKEND has no valid storage_account_name (the state and the apply lock live there)"
# The resource groups are needed for the leftovers check; read them before any credential exists.
tfvar() { printf '%s\n' "$LP_TFVARS" | sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" | head -1; }
rg=$(tfvar resource_group_name)
storage_rg=$(tfvar persistent_storage_resource_group)
key_id=$(tfvar key_vault_key_id)   # empty: Microsoft-managed keys, and no key checks
set_id=$(tfvar disk_encryption_set_id)
storage_identity_id=$(tfvar storage_encryption_identity_id)
# The NeuralSearch appliance is in ns_resource_group_name, by default <resource group>-search.
search_rg=""
tfvar_on() { printf '%s\n' "$LP_TFVARS" | grep -E "^[[:space:]]*$1[[:space:]]*=[[:space:]]*true[[:space:]]*(#.*)?\$" >/dev/null; }
if tfvar_on ns_provision; then
  search_rg=$(tfvar ns_resource_group_name); search_rg=${search_rg:-$rg-search}
fi
[[ "$rg" =~ ^[A-Za-z0-9._()-]{1,90}$ ]] || die "LP_TFVARS has no valid resource_group_name"
[ -z "$storage_rg" ] || [[ "$storage_rg" =~ ^[A-Za-z0-9._()-]{1,90}$ ]] || die "LP_TFVARS has an invalid persistent_storage_resource_group"
[ -z "$search_rg" ] || [[ "$search_rg" =~ ^[A-Za-z0-9._()-]{1,90}$ ]] || die "LP_TFVARS has an invalid ns_resource_group_name"
if [ -n "$key_id$set_id$storage_identity_id" ]; then
  [ -n "$key_id" ] && [ -n "$set_id" ] && [ -n "$storage_identity_id" ] \
    || die "LP_TFVARS must set key_vault_key_id, disk_encryption_set_id and storage_encryption_identity_id together"
fi
want_floats=$(printf '%s\n' "$LP_TFVARS" | sed -n 's/^[[:space:]]*floating_ip_count[[:space:]]*=[[:space:]]*\([0-9]*\).*/\1/p' | tail -1)
want_floats=${want_floats:-3}   # the wrapper's default when the inputs leave it out
# The services that get private endpoints, and the DNS zones that must be empty again after the destroy.
pe_services=() dns_zones=()
for service in storage keyvault appconfig; do
  ! tfvar_on "create_${service}_private_endpoint" || pe_services+=("$service")
done
if [ "${#pe_services[@]}" -gt 0 ]; then
  for key in {blob,keyvault,appconfig}_private_dns_zone_id private_link_{keyvault,appconfig}_dns_zone_id; do
    zone=$(tfvar "$key")
    [ -n "$zone" ] || continue
    [[ "$zone" =~ ^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/Microsoft\.Network/privateDnsZones/[A-Za-z0-9.-]+$ ]] \
      || die "LP_TFVARS has an invalid $key"
    dns_zones+=("$zone")
  done
  command -v getent >/dev/null || die "getent is not installed"
fi
[[ "${ARM_CLIENT_ID:-}" =~ ^[0-9a-f-]{36}$ ]] && [[ "${ARM_TENANT_ID:-}" =~ ^[0-9a-f-]{36}$ ]] && [[ "${ARM_SUBSCRIPTION_ID:-}" =~ ^[0-9a-f-]{36}$ ]] \
  || die "ARM_CLIENT_ID, ARM_TENANT_ID and ARM_SUBSCRIPTION_ID must be GUIDs"
if [ "$auth" = oidc ]; then
  [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] && [ -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ] \
    || die "--auth oidc needs ACTIONS_ID_TOKEN_REQUEST_URL and ACTIONS_ID_TOKEN_REQUEST_TOKEN (a job with id-token: write)"
  # Kept as shell variables for fetch_oidc only: nothing this script starts inherits them, so
  # Terraform and its providers cannot mint GitHub tokens for other audiences.
  export -n ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN
fi
for tool in git terraform az jq curl sha256sum setsid timeout pkill; do command -v "$tool" >/dev/null || die "$tool is not installed"; done

# Per-run name: "lp" + lane letter + run id in base 36 + "-" + attempt. The wrapper allows 15
# characters. The run id has no leading zero, so bash reads it as decimal.
lane=${auth:0:1}
b36() { local n=$1 d=0123456789abcdefghijklmnopqrstuvwxyz s=""; while [ "$n" -gt 0 ]; do s="${d:n%36:1}$s"; n=$((n / 36)); done; echo "${s:-0}"; }
name="lp${lane}$(b36 "$run_id")-$attempt"
[ "${#name}" -le 15 ] || die "deployment name $name is longer than 15 characters"
run_tag="${run_id}-${attempt}-${lane}"   # carries the attempt, so a retry never inherits an earlier attempt's leftovers
state_key="lp/azure/${run_tag}.tfstate"
created=$(date -u +%Y-%m-%dT%H:%M:%SZ)

umask 077
# A new directory every run: an old run's logs must never be appended to or scanned with this one's.
mkdir -m 700 -- "$log_dir" || die "cannot create $log_dir (it must not exist yet)"
log_dir=$(cd "$log_dir" && pwd)
: >"$log_dir/MANIFEST.sha256"
work=$(mktemp -d) || die "mktemp failed"
refresher=""
# Until the full cleanup below takes over, any exit removes the work directory (az's token cache and
# the OIDC token) and stops the token refresher, keeping the exit status.
early_cleanup() { [ -n "$refresher" ] && kill "$refresher" 2>/dev/null; cd / && rm -rf "$work"; }
trap early_cleanup EXIT
trap 'exit 3' INT TERM HUP
scratch_logs=$(mktemp -d "$work/l.XXXXXXXXXX") || die "mktemp failed"

# Tool configuration lives in the run's own directory, never a shared or operator one.
export HOME="$work/home" AZURE_CONFIG_DIR="$work/azure" TF_CLI_CONFIG_FILE="$work/terraformrc"
export TF_PLUGIN_CACHE_DIR="$work/plugins" TF_IN_AUTOMATION=1 TF_INPUT=0 CHECKPOINT_DISABLE=1
mkdir -p "$HOME" "$AZURE_CONFIG_DIR" "$TF_PLUGIN_CACHE_DIR"
: >"$TF_CLI_CONFIG_FILE"

step() { printf '%-14s %s\n' "$1" "$2"; }
result=0      # 0 pass, 1 fail, 3 not tested
completed=0   # set on the last line of the lifecycle; a run that stops anywhere else is not a pass
applied=0     # set before the first apply, so the destroy runs whatever happens next

# --- Login -------------------------------------------------------------------------------------
export AZURE_CLIENT_ID="$ARM_CLIENT_ID" AZURE_TENANT_ID="$ARM_TENANT_ID" ARM_USE_AZUREAD=true
token_file="$work/oidc.token"
fetch_oidc() { # write a fresh GitHub OIDC token for Entra ID to $token_file; never printed
  local t tmp
  # The request token goes to curl on stdin, never on its command line.
  t=$(printf 'Authorization: Bearer %s\n' "$ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
        | curl -fsS --max-time 30 --retry 3 -H @- \
            "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=api://AzureADTokenExchange" | jq -r .value) || return 1
  [ -n "$t" ] && [ "$t" != null ] || return 1
  tmp=$(mktemp "$work/tok.XXXXXXXXXX") || return 1
  printf '%s' "$t" >"$tmp" && mv "$tmp" "$token_file"
}
login_at=0
az_login() {
  if [ "$auth" = msi ]; then
    timeout 300 az login --identity --client-id "$ARM_CLIENT_ID" --allow-no-subscriptions || return 1
  else
    # az has no option that reads the token from a file, so this one stays on its command line for
    # the few seconds the login takes. The token lasts minutes; the OIDC lane runs only on runners
    # nobody else uses.
    fetch_oidc && timeout 300 az login --service-principal -u "$ARM_CLIENT_ID" --tenant "$ARM_TENANT_ID" \
      --federated-token "$(cat "$token_file")" --allow-no-subscriptions || return 1
  fi
  timeout 120 az account set --subscription "$ARM_SUBSCRIPTION_ID" || return 1
  login_at=$(date +%s)
}
az_fresh() { # az keeps the OIDC login only until its access token expires; log in again after 40 min
  lock_check
  [ "$auth" = oidc ] || return 0
  [ $(( $(date +%s) - login_at )) -lt 2400 ] && return 0
  az_login >>"$log_dir/az-login.log" 2>&1 || echo "$(date -u +%H:%M:%S) re-login failed" >>"$log_dir/az-login.log"
}
if [ "$auth" = msi ]; then
  export ARM_USE_MSI=true AZURE_TOKEN_CREDENTIALS=ManagedIdentityCredential
else
  # azurerm reads ARM_OIDC_TOKEN_FILE_PATH; the qumulo provider and azapi (azidentity) read
  # AZURE_FEDERATED_TOKEN_FILE. GitHub's tokens are short-lived, so a background loop keeps the
  # file fresh for the whole run, and stops by itself if this script is gone.
  export ARM_USE_OIDC=true ARM_OIDC_TOKEN_FILE_PATH="$token_file" AZURE_FEDERATED_TOKEN_FILE="$token_file"
  export AZURE_TOKEN_CREDENTIALS=WorkloadIdentityCredential
fi
if ! az_login >"$log_dir/az-login.log" 2>&1; then
  step login FAILED; echo "RESULT not-tested"; exit 3
fi
if [ "$auth" = oidc ]; then
  parent=$$
  # No stdout, so it never holds the caller's pipe open; stopping it also stops its sleep.
  ( s=""
    trap '[ -n "$s" ] && kill "$s" 2>/dev/null; exit 0' TERM
    while kill -0 "$parent" 2>/dev/null; do
      if fetch_oidc; then d=240; else d=15; fi
      sleep "$d" & s=$!; wait "$s"
    done ) </dev/null >/dev/null 2>>"$log_dir/oidc-refresh.log" &
  refresher=$!
fi
step login ok

# --- Wrapper checkout and run configuration ------------------------------------------------------
# A full clone, not a partial one: in a partial clone, checking out an unknown commit fetches it by
# id, and GitHub serves commits from every fork of the repository that way. The commit must be on
# one of the wrapper's own branches or tags.
if ! { git -c advice.detachedHead=false clone --quiet --no-checkout "$repo" "$work/wrapper" \
       && GIT_NO_LAZY_FETCH=1 git -C "$work/wrapper" cat-file -e "$ref^{commit}" \
       && [ -n "$(GIT_NO_LAZY_FETCH=1 git -C "$work/wrapper" for-each-ref --count=1 --contains "$ref" refs/remotes/origin refs/tags)" ] \
       && git -C "$work/wrapper" -c advice.detachedHead=false checkout --quiet "$ref"; } >"$log_dir/clone.log" 2>&1; then
  step checkout "FAILED (not a commit on the wrapper's branches or tags)"; echo "RESULT not-tested"; exit 3
fi
if [ "$require_merged" = 1 ] \
   && ! GIT_NO_LAZY_FETCH=1 git -C "$work/wrapper" merge-base --is-ancestor "$ref" origin/main 2>>"$log_dir/clone.log" \
   && [ -z "$(GIT_NO_LAZY_FETCH=1 git -C "$work/wrapper" tag --points-at "$ref" 2>>"$log_dir/clone.log")" ]; then
  step checkout "FAILED (not on main and not tagged)"; echo "RESULT not-tested"; exit 3
fi
step checkout "${ref:0:12}"
cd "$work/wrapper" || exit 3

# Variable files that come with the ref would be loaded automatically; the run's inputs are the
# only ones used. (A -var-file also outranks them, but a stray file could still set other variables.)
find . -maxdepth 1 \( -name '*.auto.tfvars' -o -name '*.auto.tfvars.json' -o -name 'terraform.tfvars' -o -name 'terraform.tfvars.json' \) -delete

# The repository's backend block names placeholder storage; an override takes the run's instead.
printf 'terraform {\n  backend "azurerm" {}\n}\n' >zz_ci_backend_override.tf
{
  printf '%s\n' "$LP_BACKEND" | grep -v -E '^[[:space:]]*use_azuread_auth[[:space:]]*='
  echo "key       = \"$state_key\""
  # Read and write the state blob as the deployer (Azure RBAC on the container), never with the
  # storage account's access key: without this the backend calls listKeys, and the key gives full
  # control of every container in the account.
  echo 'use_azuread_auth = true'
  if [ "$auth" = msi ]; then echo 'use_msi   = true'; else echo 'use_oidc  = true'; fi
  echo "client_id = \"$ARM_CLIENT_ID\""
  echo "tenant_id = \"$ARM_TENANT_ID\""
} >"$work/backend.hcl"

if [ -n "$provider_version" ]; then
  cat >zz_ci_provider_override.tf <<EOF
terraform {
  required_providers {
    qumulo = {
      source  = "qumulo-terraform-registry.s3.us-east-1.amazonaws.com/qumulo/qumulo"
      version = "= $provider_version"
    }
  }
}
EOF
fi

# The tag that node_tags gives each node VM its own value of; every other resource gets this one value.
# Empty: the tag is not set.
window=""
node_tags_line() { # $1 prefix of the values; 24 of them, so a later nodes= step needs no longer list
  echo "node_tags = { ci_window = [$(seq -s ', ' -f "\"$1-%g\"" 1 24)] }"
}
write_vars() { # $1: an extra tag line, or empty. At most 14 tags: Key Vault caps objects at 15.
  {
    printf '%s\n' "$LP_TFVARS"
    echo "deployment_name = \"$name\""
    cat <<EOF
tags = {
  ci_run       = "$run_tag"
  ci_repo      = "qumulo-terraform-azure"
  ci_created   = "$created"
  department   = "se"
  owner        = "$owner"
  purpose      = "least-privilege-ci"
  long_running = "false"
  ${window:+ci_window    = \"$window\"}
  $1
}
EOF
  } >"$work/ci.tfvars"
}
[ -z "$start_nodes" ] || window="start-shared"
write_vars ""

# One Terraform command: provider log and stderr per step, moved into the log directory and hashed
# the moment it ends. (TF_LOG_PATH is in the environment of everything Terraform starts, so the
# scratch directory hides nothing from the code under test; it only keeps the logs in one place.)
# Set tf_session=1 to run Terraform in its own session, out of reach of signals sent to the job's
# process group.
tf_session=0
tf() { # $1 log name (unique per run), rest: terraform arguments
  local s=$1 rc f; shift
  if [ "$tf_session" = 1 ]; then
    TF_LOG_PROVIDER=INFO TF_LOG_PATH="$scratch_logs/$s.tf.log" \
      setsid -w terraform "$@" >"$scratch_logs/$s.stdout" 2>"$scratch_logs/$s.stderr" </dev/null
  else
    TF_LOG_PROVIDER=INFO TF_LOG_PATH="$scratch_logs/$s.tf.log" \
      terraform "$@" >"$scratch_logs/$s.stdout" 2>"$scratch_logs/$s.stderr"
  fi
  rc=$?
  for f in "$s.tf.log" "$s.stdout" "$s.stderr"; do
    [ -f "$scratch_logs/$f" ] || : >"$scratch_logs/$f"
    mv "$scratch_logs/$f" "$log_dir/$f" && (cd "$log_dir" && sha256sum "$f") >>"$log_dir/MANIFEST.sha256"
  done
  lock_check
  return "$rc"
}
lock_error() { grep -q -F 'Error acquiring the state lock' "$log_dir/$1.stderr" "$log_dir/nexus-retry-$1.stderr" 2>/dev/null; }
# A plan that failed only because Nexus did not answer while the provider started says nothing about
# the wrapper, so it is made once more. The second try has its own logs, nexus-retry-<name>, and its
# result counts whatever it is.
tf_plan() { # $1 log name, rest: terraform plan arguments
  local s=$1 rc; shift
  tf "$s" plan "$@"; rc=$?
  if [ "$rc" = 1 ] && grep -q -F 'Error: Could not contact Nexus' "$log_dir/$s.stderr"; then
    sleep 30
    tf "nexus-retry-$s" plan "$@"; rc=$?
  fi
  return "$rc"
}
# The create registers the cluster with Nexus before it makes anything. When that one call ends in a
# server error of Nexus and the provider says that nothing was changed, the create is made once more.
nexus_refused_create() {
  local text; text=$(tr -s '[:space:]' ' ' <"$log_dir/apply.stderr")
  [[ "$text" == *"Error: Could not register cluster with Nexus "*"(HTTP 5"[0-9][0-9]")"*" Nothing was changed."* ]] \
    && [ "$(grep -c '^Error: ' "$log_dir/apply.stderr")" = 1 ]
}
vars=(-var-file="$work/ci.tfvars")
# Optional steps change one setting each through a second file, which outranks the first.
# The settings of start-nodes are in it from the create on.
: >"$work/step.tfvars"
if [ -n "$start_nodes" ]; then
  # The node-tags step sets other values than these, so that it changes something.
  { echo "node_count = $start_nodes"; node_tags_line start; } >"$work/step.tfvars"
  # The cluster answers DNS queries for this name with its floating IPs, so it needs some. Nobody owns
  # a name under example.com, and nothing looks it up.
  [ "$want_floats" = 0 ] || echo "cluster_fqdn = \"$name.example.com\"" >>"$work/step.tfvars"
fi
[ "$protect" = 0 ] || echo "deletion_protection = true" >>"$work/step.tfvars"
vars+=(-var-file="$work/step.tfvars")

# --- Destroy and leak check, whatever happened before ---------------------------------------------
leak=0
list_until=0  # set after the destroy: how long the listings may wait for Azure's list to catch up
record_left() { # check_group's $left, with its group $g, to the log directory
  [ -z "$left" ] || printf '%s\n' "$left" | awk -v g="$g" '{ print g "\t" $0 }' >>"$log_dir/leftovers.tsv"
}
check_group() { # $1 resource group: anything tagged with this run attempt, or named for it.
  # $2 its label on stdout; the group's name stays in the log directory.
  local g=$1 label=$2 all left=""
  # Azure's list lags behind deletes, so what it shows is listed again until it is gone or the time
  # is up. What the last listing shows is left behind.
  while :; do
    if ! all=$(timeout 300 az resource list -g "$g" \
          --query "[?tags.ci_run=='$run_tag' || name=='$name' || starts_with(name, '$name-')].[type, name]" \
          -o tsv 2>>"$log_dir/leftovers.stderr"); then
      # The provider deletes the search group when it created it, and a group that is gone holds nothing.
      if [ "$label" = search ] && [ "$(az group exists -n "$g" 2>>"$log_dir/leftovers.stderr")" = false ]; then
        step leftovers "none in the $label group"; return
      fi
      record_left  # what the listing before showed, if anything
      step leftovers "UNKNOWN in the $label group (listing failed)"; leak=1; return
    fi
    left=$all
    [ -n "$left" ] && [ "$(date +%s)" -lt "$list_until" ] || break
    sleep 30
  done
  if [ -n "$left" ]; then
    record_left
    step leftovers "FOUND $(printf '%s\n' "$left" | wc -l) in the $label group (see leftovers.tsv)"; leak=1
  else
    step leftovers "none in the $label group"
  fi
}
key_principals="" key_principals_read=0
record_key_principals() { # the object IDs of the identities that this cluster made; none may hold rights on the key's vault
  local vms sets identities
  vms=$(timeout 300 az vm list -g "$rg" --query "[?starts_with(name, '$name-')].identity.principalId" -o tsv 2>>"$log_dir/key-grants.stderr") \
    && sets=$(timeout 300 az disk-encryption-set list -g "$rg" --query "[?starts_with(name, '$name-')].identity.principalId" -o tsv 2>>"$log_dir/key-grants.stderr") \
    && identities=$(timeout 300 az identity list -g "$rg" --query "[?starts_with(name, '$name-')].principalId" -o tsv 2>>"$log_dir/key-grants.stderr") \
    || return 1
  key_principals=$(printf '%s\n' "$vms" "$sets" "$identities" | grep . | sort -u)
  key_principals_read=1
}
vault_grants() { # $1 object ID: "<role definition ID> <assignment ID>" for each role it holds on the key's vault
  timeout 300 az rest --method get --url "${key_id%/keys/*}/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&\$filter=principalId%20eq%20'$1'" \
    --query 'value[].[properties.roleDefinitionId, id]' -o tsv 2>>"$log_dir/key-grants.stderr"
}
supplied_principal() { # $@ an az command that prints an object ID: prints nothing when Azure says the resource is gone, and fails when it can't be read
  timeout 300 az "$@" -o tsv 2>"$work/principal.stderr" && return
  cat "$work/principal.stderr" >>"$log_dir/key-grants.stderr"
  # Only these codes: a failed login can say "was not found" too.
  grep -q -E 'Resource(Group)?NotFound' "$work/principal.stderr"
}
check_key_grants() { # the supplied set, identity and their role assignments must outlive the cluster, and it may leave none of its own
  local crypto=e147488a-f6f5-4113-8e2d-b22465e65bf6 reader=acdd72a7-3385-48ef-bd42-f606fba81ae7
  local pause try id left gone unread found set_principal identity_principal what principal role
  # Azure can list a deleted role assignment for a while.
  pause=$(( list_until - $(date +%s) ))
  [ "$pause" -le 0 ] || sleep "$pause"
  for try in 1 2 3 4 5 6 7; do
    [ "$try" = 1 ] || sleep 30
    left="" gone="" unread=0
    [ "$key_principals_read" = 1 ] || unread=1
    for id in $key_principals; do
      if found=$(vault_grants "$id"); then [ -z "$found" ] || left+="$found"$'\n'; else unread=1; fi
    done
    set_principal=$(supplied_principal disk-encryption-set show --ids "$set_id" --query identity.principalId) || set_principal=unread
    identity_principal=$(supplied_principal identity show --ids "$storage_identity_id" --query principalId) || identity_principal=unread
    while read -r what role principal; do
      if [ "$principal" = unread ]; then unread=1
      elif [ -z "$principal" ]; then gone+="$what"$'\n'
      elif ! found=$(vault_grants "$principal"); then unread=1
      elif ! grep -q -i "/roleDefinitions/$role" <<<"$found"; then gone+="$what's role $role on the vault"$'\n'; fi
    done <<<"disk-encryption-set $crypto $set_principal
disk-encryption-set $reader $set_principal
storage-identity $crypto $identity_principal"
    [ "$unread" = 1 ] || [ -n "$left$gone" ] || { step key-grants "ok (supplied set and identity kept, nothing else left)"; return; }
  done
  [ -z "$left$gone" ] || {
    printf 'left:\n%sgone:\n%s' "$left" "$gone" >"$log_dir/key-grants.txt"
    (cd "$log_dir" && sha256sum key-grants.txt) >>"$log_dir/MANIFEST.sha256"
  }
  [ -z "$left" ] || { step key-grants "FAILED ($(printf '%s' "$left" | grep -c .) left, see key-grants.txt)"; leak=1; }
  [ -z "$gone" ] || { step key-grants "FAILED (supplied set, identity or role gone, see key-grants.txt)"; result=1; }
  [ "$unread" = 0 ] || { step key-grants "FAILED (could not be read)"; leak=1; }
}
check_zones() { # with private endpoints: only what Azure and the CI made themselves is left in the DNS zones
  local az_log=leftovers.stderr zone sub g n records links left unread
  [ "${#dns_zones[@]}" -gt 0 ] || return 0
  while :; do
    left="" unread=0
    for zone in "${dns_zones[@]}"; do
      IFS=/ read -r _ _ sub _ g _ _ _ n <<<"$zone"
      # Azure makes the SOA record with the zone, so a listing without it is not a real one.
      if records=$(az_short network private-dns record-set list --subscription "$sub" -g "$g" -z "$n" --query "[].[type, name]" -o tsv) \
        && grep -q $'/SOA\t' <<<"$records" \
        && links=$(az_short network private-dns link vnet list --subscription "$sub" -g "$g" -z "$n" --query "[?name!='ci-prelink'].[type, name]" -o tsv); then
        # The CI links a zone before the run when the provider writes its records: ci-prelink, which stays.
        left+=$(printf '%s\n' "$records" "$links" | awk -v z="$n" 'NF && !/\/SOA\t/ { print z "\t" $0 }')$'\n'
      else
        unread=1
      fi
    done
    left=$(grep . <<<"$left")
    [ "$unread" = 1 ] || [ -n "$left" ] || { step leftovers "none in the DNS zones"; return; }
    [ "$(date +%s)" -lt "$list_until" ] || break
    sleep 30
  done
  leak=1
  [ -z "$left" ] || printf '%s\n' "$left" >>"$log_dir/leftovers.tsv"
  if [ "$unread" = 1 ]; then
    step leftovers "UNKNOWN in the DNS zones (listing failed)"
  else
    step leftovers "FOUND $(printf '%s\n' "$left" | wc -l) in the DNS zones (see leftovers.tsv)"
  fi
}
# --- Deletion protection -------------------------------------------------------------------------
# The provider puts a CanNotDelete lock on each node VM, each storage account and the NeuralSearch VM.
# It refuses a destroy while its state says deletion_protection = true, and the refresh writes true
# there when every one of these resources has its lock. Before it deletes a resource, it removes that
# resource's lock itself, so only this value in the state can stop the destroy.
unlocked=0   # set once protection is off and no lock is left
# INT and TERM are ignored during the cleanup, and az inherits that, so a call that hangs is killed.
# A caller sets az_log to have the errors in another file.
az_short() { timeout -k 5 60 az "$@" 2>>"$log_dir/${az_log:-locks.stderr}"; }
own_locks() { # the ids of the provider's locks on this run's VMs and storage accounts, in small letters
  # A group that can't be listed makes this fail, but the locks of the others are still printed.
  local g ids rc=0 end='/providers/microsoft\.authorization/locks/qumulo-deletion-protection$'
  for g in "$rg" ${storage_rg:+"$storage_rg"} ${search_rg:+"$search_rg"}; do
    if ids=$(az_short lock list -g "$g" --query "[?name=='qumulo-deletion-protection'].id" -o tsv); then
      # The provider adds six random characters to the name, and the storage accounts have no hyphens.
      printf '%s\n' "${ids,,}" | grep -E "/virtualmachines/$name-[^/]+$end|/storageaccounts/${name//-/}[a-z0-9]{6}([0-9]+|diag)$end"
    elif [ "$g" != "$search_rg" ] || [ "$(az_short group exists -n "$g")" != false ]; then
      rc=1
    fi
  done
  return "$rc"
}
check_locked() { # $1 step label: every resource that must have a lock has one, and nothing else of this run does
  local try nodes stores search locks want
  for try in {1..7}; do   # Azure's lists lag, so give them 2 minutes
    [ "$try" = 1 ] || sleep 20
    az_fresh
    nodes=$(az_short vm list -g "$rg" --query "[?starts_with(name, '$name-') && contains(name, '-node-')].id" -o tsv) || continue
    stores=$(az_short storage account list -g "${storage_rg:-$rg}" --query "[?tags.ci_run=='$run_tag'].id" -o tsv) || continue
    search=""
    [ -z "$search_rg" ] || search=$(az_short vm list -g "$search_rg" --query "[?starts_with(name, '$name-') && contains(name, '-search')].id" -o tsv) || continue
    locks=$(own_locks) || continue
    # A listing without read rights comes back empty, so each kind must show something.
    if [ -z "$nodes" ] || [ -z "$stores" ] || { [ -n "$search_rg" ] && [ -z "$search" ]; }; then continue; fi
    want=$(printf '%s\n' "$nodes" "$stores" "$search" | grep . | sed 's|$|/providers/microsoft.authorization/locks/qumulo-deletion-protection|')
    [ "$(sort <<<"${want,,}")" != "$(sort <<<"$locks")" ] || {
      step protection "ok ($(grep -c . <<<"$nodes") node VMs, $(grep -c . <<<"$stores") storage accounts, $(grep -c . <<<"$search") NeuralSearch VMs locked after $1)"
      return
    }
  done
  printf 'after %s\nwant:\n%s\ngot:\n%s\n' "$1" "${want-}" "${locks-}" >>"$log_dir/locks.txt"
  step protection "FAILED after $1 (see locks.txt)"; result=1
}
check_unlocked() { # after protection was turned off: none of this run's locks is left
  local try locks=""
  for try in {1..7}; do
    [ "$try" = 1 ] || sleep 20
    az_fresh
    locks=$(own_locks) && [ -z "$locks" ] && { unlocked=1; step protection "ok (no locks left)"; return; }
  done
  printf 'left:\n%s\n' "$locks" >>"$log_dir/locks.txt"
  step protection "FAILED (locks left or not readable, see locks.txt)"; result=1
}
set_protection() { # $1 true or false, $2 log name: one apply that changes only deletion_protection
  sed -i '/^deletion_protection *=/d' "$work/step.tfvars"
  echo "deletion_protection = $1" >>"$work/step.tfvars"
  tf "$2" apply -no-color -auto-approve "${vars[@]}"
}
protection_off() { # $1 log name
  if set_protection false "$1"; then
    step protection-off ok
    check_unlocked
  else
    step protection-off FAILED; result=1
  fi
}
drop_locks() { # for a run that ended with protection on: deletes its locks; 3 minutes of tries, up to 7 when every call hangs
  # No apply here: on a half-made or half-changed cluster it would first go on with what failed.
  # With the locks gone, the refresh of the destroy finds protection off.
  local end id ids
  end=$(( $(date +%s) + 180 ))
  while :; do
    ids=$(own_locks) && [ -z "$ids" ] && { unlocked=1; step protection-off "ok (no locks left before the destroy)"; return; }
    for id in $ids; do
      [ "$(date +%s)" -lt "$end" ] || break
      # "az lock delete" first lists the locks of the whole subscription, which the deployer may not read.
      az_short rest --method delete --url "$id?api-version=2016-09-01" >/dev/null || true
    done
    [ "$(date +%s)" -lt "$end" ] || break
    sleep 10
  done
  step protection-off "not complete (see locks.stderr)"
}
clear_protection() { # writes deletion_protection = false into the state, where it is true
  # Needed when the refresh can't read the locks: it then keeps true, for example on a cluster without
  # its key vault, and no apply can change that. The provider removes the real locks as it deletes.
  # The state holds secrets, so it stays in the work directory.
  local state="$work/state.json"
  # shellcheck disable=SC2016  # a jq program
  local flags='(.resources[]? | select(.type == "qumulo_filesystem_azure" or .type == "qumulo_neuralsearch_azure")
    | .instances[]?.attributes | select(.deletion_protection == true) | .deletion_protection)'
  timeout -k 5 120 setsid -w terraform state pull >"$state" 2>>"$log_dir/locks.stderr" </dev/null \
    && jq -e "[$flags] | length > 0" "$state" >/dev/null 2>>"$log_dir/locks.stderr" \
    && jq "$flags = false | .serial += 1" "$state" >"$state.new" 2>>"$log_dir/locks.stderr" \
    && timeout -k 5 120 setsid -w terraform state push "$state.new" >/dev/null 2>>"$log_dir/locks.stderr" </dev/null
  rm -f "$state" "$state.new"
}
finish() {
  # Cleanup must not be cut short. INT, TERM, HUP and PIPE are ignored from here on (with PIPE
  # ignored, a vanished stdout only makes printf fail), and Terraform runs in its own session,
  # because Terraform handles INT and TERM itself whatever it inherits. Only a kill of the whole
  # process tree, or SIGKILL, can stop it; the scheduled sweep covers that.
  trap '' INT TERM HUP PIPE
  trap - EXIT
  # The signal may have come inside a function, whose az_log would still hold here.
  local az_log=locks.stderr
  [ "$completed" = 1 ] || [ "$result" != 0 ] || result=3
  if [ "$applied" = 1 ]; then
    tf_session=1
    : >"$cleaning_up"   # the renewer of the apply lock no longer stops Terraform
    az_fresh
    [ -z "$key_id" ] || record_key_principals
    [ ! -f "$log_dir/encryption-key.txt" ] || (cd "$log_dir" && sha256sum encryption-key.txt) >>"$log_dir/MANIFEST.sha256"
    [ "$protect" = 0 ] || [ "$unlocked" = 1 ] || drop_locks
    if tf destroy destroy -auto-approve -no-color "${vars[@]}"; then
      step destroy ok
    elif clear_protection; tf destroy-retry destroy -auto-approve -no-color -refresh=false "${vars[@]}"; then
      step destroy "ok (retried without refresh)"
    else
      step destroy FAILED; [ "$result" = 0 ] && result=1
    fi
    # Stop the refresher first so two writers never race on the token file, then log in again so
    # the listing never runs on an expired token, and check both groups.
    [ -n "$refresher" ] && kill "$refresher" 2>/dev/null; refresher=""
    az_login >>"$log_dir/az-login.log" 2>&1 || true
    list_until=$(( $(date +%s) + 180 ))   # one limit for all the groups: the lag starts at the destroy
    check_group "$rg" deployment
    [ -n "$storage_rg" ] && check_group "$storage_rg" storage
    [ -n "$search_rg" ] && check_group "$search_rg" search
    check_zones
    [ -z "$key_id" ] || check_key_grants
  fi
  release_lock
  [ -n "$refresher" ] && kill "$refresher" 2>/dev/null
  cd / && rm -rf "$work"
  case "$result" in
    0) echo "RESULT pass" ;;
    1) echo "RESULT fail" ;;
    *) echo "RESULT not-tested" ;;
  esac
  if [ "$leak" = 1 ]; then echo "RESULT leak"; exit 4; fi
  exit "$result"
}
trap finish EXIT
trap 'result=3; exit' INT TERM HUP

# A node NIC of this run attempt: named for it, attached to one of its node VMs (the same "-node-"
# rule node_vm_ids uses), and not tagged for any other run. Counting and the float-reattach delete
# both use it, so nothing outside this deployment is ever touched. A private endpoint's NIC is named for
# the run too, but has no VM.
# shellcheck disable=SC2016  # a jq program: $p and $t are jq variables
owned_nic='def owned: (.name | startswith($p))
  and ((.virtualMachine.id // "") | split("/") | last // "" | (startswith($p) and contains("-node-")))
  and ((.tags.ci_run // $t) == $t);'
node_vm_ids() { # the cluster's node VMs as "name vmId", sorted; a replaced node gets a new vmId
  timeout 300 az vm list -g "$rg" --query "[?starts_with(name, '$name-') && contains(name, '-node-')].[name, vmId]" -o tsv 2>>"$log_dir/vms.stderr" | sort
}
vm_sizes() { # $1 resource group, $2 text in the VM name: this run's VMs as "vmId size", sorted.
  # Every caller expects at least one VM, so a failed or empty list is read again, twice.
  local out try
  for try in 1 2 3; do
    [ "$try" = 1 ] || sleep 20
    out=$(timeout 300 az vm list -g "$1" --query "[?starts_with(name, '$name-') && contains(name, '$2')].[vmId, hardwareProfile.vmSize]" -o tsv 2>>"$log_dir/vms.stderr") \
      && [ -n "$out" ] && { printf '%s\n' "$out" | sort; return 0; }
  done
  return 1
}
check_resize() { # $1 step, $2 VMs before, $3 VMs after; for ns-vm-type also $4 and $5, the node VMs before and after
  local want=${1#*=} before after sizes kept
  before=$(printf '%s\n' "$2" | grep -c .)
  after=$(printf '%s\n' "$3" | grep -c .)
  sizes=$(printf '%s\n' "$3" | cut -f2 | sort -u)
  kept=$(comm -12 <(printf '%s\n' "$2" | cut -f1 | sort) <(printf '%s\n' "$3" | cut -f1 | sort) | grep -c .)
  # As many VMs as before, all of the new size, and none that had it already.
  if [ "$before" -gt 0 ] && [ "$after" = "$before" ] && [ "$sizes" = "$want" ] \
    && ! printf '%s\n' "$2" | cut -f2 | grep -qxF "$want"; then
    case "$1" in
      vm-type=*) [ "$kept" = 0 ] && { step resize "ok ($after node VMs replaced, all $want)"; return 0; } ;;
      *) [ "$after" = 1 ] && [ "$kept" = 1 ] && [ -n "$4" ] && [ "$4" = "$5" ] && { step resize "ok (same VM, now $want)"; return 0; } ;;
    esac
  fi
  step resize "FAILED (see resize-vms.txt)"; result=1
  printf '%s\nbefore:\n%s\nafter:\n%s\nnodes before:\n%s\nnodes after:\n%s\n' "$1" "$2" "$3" "${4-}" "${5-}" >>"$log_dir/resize-vms.txt"
}
check_encryption_key() { # $1 step label: every disk uses the supplied set, and every storage account the key through the supplied identity
  local vault key set group list disks='' accounts nodes read_disks=1 log="$log_dir/encryption-key.txt"
  [ -n "$key_id" ] || return 0
  az_fresh
  key=${key_id##*/} vault=${key_id%/keys/*}; vault=${vault##*/}
  # The key's address in Azure, "https://<vault>.<suffix>/keys/<key>[/<version>]", in lower case.
  # The provider keeps Microsoft-managed keys on the package storage account of an air-gapped
  # deployment, named after the deployment and its random suffix, without hyphens.
  nodes=$(node_vm_ids | grep -c .)
  for group in "$rg" ${search_rg:+"$search_rg"}; do # the NeuralSearch VM is in a group of its own
    list=$(timeout 300 az disk list -g "$group" -o json 2>>"$log_dir/encryption-key.stderr" \
      | jq -r --arg p "$name-" '
          .[] | (.managedBy // "" | split("/") | last // "") as $vm | select($vm | startswith($p))
          | "\($vm) \(.name) \(.encryption.diskEncryptionSetId // "-" | ascii_downcase)"' 2>>"$log_dir/encryption-key.stderr") \
      && [ -n "$list" ] || read_disks=0
    disks+=${disks:+$'\n'}$list
  done
  if [ "$read_disks" = 0 ] \
    || ! set=$(timeout 300 az disk-encryption-set show --ids "$set_id" -o json 2>>"$log_dir/encryption-key.stderr" \
      | jq -r --arg want "https://$vault." --arg key "/keys/$key" '
          (.activeKey.keyUrl // "" | ascii_downcase) as $url
          | select(($url | startswith($want | ascii_downcase)) and ($url + "/" | contains(($key | ascii_downcase) + "/")))
          | .id | ascii_downcase' 2>>"$log_dir/encryption-key.stderr") \
    || ! accounts=$(timeout 300 az storage account list -g "$rg" -o json 2>>"$log_dir/encryption-key.stderr" \
      | jq -r --arg t "$run_tag" --arg skip "^${name//-/}[a-z0-9]{6}stg$" '
          .[] | select(.tags.ci_run == $t and (.name | test($skip) | not)) | .encryption
          | "\(.keySource // "-") \(.keyVaultProperties.keyVaultUri // "-") \(.keyVaultProperties.keyName // "-") \(.encryptionIdentity.encryptionUserAssignedIdentity // .identity.userAssignedIdentity // "-")" | ascii_downcase' 2>>"$log_dir/encryption-key.stderr") \
    || [ "$nodes" = 0 ] || [ -z "$accounts" ] \
    || [ "$(awk '$1 ~ /-node-/ { print $1 }' <<<"$disks" | sort -u | grep -c .)" != "$nodes" ]; then
    step encryption-key "FAILED (could not be read)"; result=1; return
  fi
  printf 'after %s\nsupplied set, if it uses the key:\n%s\ndisks:\n%s\nstorage accounts:\n%s\n' "$1" "$set" "$disks" "$accounts" >>"$log"
  if awk -v set="$set" '$3 != set { bad = 1 } END { exit !bad }' <<<"$disks"; then
    step encryption-key "FAILED (disks, see encryption-key.txt)"; result=1; return
  fi
  if awk -v uri="https://${vault,,}." -v key="${key,,}" -v identity="${storage_identity_id,,}" '
      !($1 == "microsoft.keyvault" && index($2, uri) == 1 && $3 == key && $4 == identity) { bad = 1 } END { exit !bad }' <<<"$accounts"; then
    step encryption-key "FAILED (storage accounts, see encryption-key.txt)"; result=1; return
  fi
  step encryption-key "ok ($(grep -c . <<<"$disks") disks, $(grep -c . <<<"$accounts") storage accounts)"
}
tags_by_vm() { # $1 resource group: "<kind> <VM name> <ci_window value>" for this run's VMs and their NICs and disks
  local kind list
  for kind in vm nic disk; do
    case "$kind" in nic) list=(network nic) ;; *) list=("$kind") ;; esac
    timeout 300 az "${list[@]}" list -g "$1" -o json 2>>"$log_dir/node-tags.stderr" \
      | jq -r --arg k "$kind" --arg p "$name-" '
          .[] | (if $k == "vm" then .name elif $k == "nic" then .virtualMachine.id // "" else .managedBy // "" end
                 | split("/") | last // "") as $vm
          | select($vm | startswith($p)) | "\($k) \($vm) \(.tags.ci_window // "-")"' 2>>"$log_dir/node-tags.stderr" || return 1
  done
}
check_node_tags() { # $1 prefix of the nodes' values, $2 the shared value, $3 how many node VMs there are
  local all want got count=$3 kind
  # With one node, "one value each" would compare nothing.
  [ "$count" -ge 3 ] || { step node-tags-check "FAILED (needs at least 3 nodes)"; result=1; return; }
  if ! all=$(tags_by_vm "$rg") || { [ -n "$search_rg" ] && ! all+=$'\n'$(tags_by_vm "$search_rg"); }; then
    step node-tags-check "FAILED (tags could not be read)"; result=1; return
  fi
  printf '%s\n' "$all" >>"$log_dir/node-tags.txt"
  want=$(seq -f "$1-%g" 1 "$count" | sort)
  got=$(awk '$1 == "vm" && $2 ~ /-node-/ { print $3 }' <<<"$all" | sort)
  [ "$got" = "$want" ] || { step node-tags-check "FAILED (node values, see node-tags.txt)"; result=1; return; }
  # A listing without read rights comes back empty, so every node must show a NIC and a disk.
  for kind in nic disk; do
    [ "$(awk -v k="$kind" '$1 == k && $2 ~ /-node-/ { print $2 }' <<<"$all" | sort -u | grep -c .)" = "$count" ] \
      || { step node-tags-check "FAILED (tags could not be read)"; result=1; return; }
  done
  for kind in ${search_rg:+vm nic disk}; do
    grep -q "^$kind .*-search " <<<"$all" || { step node-tags-check "FAILED (tags could not be read)"; result=1; return; }
  done
  # The provider does not update the tags of the NeuralSearch OS disk yet, so that disk only has to be
  # listed. Check its value too once the provider updates it.
  if awk -v shared="$2" '!($1 == "vm" && $2 ~ /-node-/) && !($1 == "disk" && $2 ~ /-search$/) && NF && $3 != shared { bad = 1 }
          END { exit !bad }' <<<"$all"; then
    step node-tags-check "FAILED (shared value, see node-tags.txt)"; result=1; return
  fi
  step node-tags-check "ok ($count node VMs, one value each)"
}
check_step_node_tags() { # the node-tags step; $1 and $2: the node VMs before and after, from node_vm_ids
  if [ -z "$2" ] || [ "$1" != "$2" ]; then
    step node-tags-check "FAILED (node VMs changed or could not be listed)"; result=1
    printf 'before:\n%s\nafter:\n%s\n' "$1" "$2" >>"$log_dir/node-tags.txt"; return
  fi
  check_node_tags node shared "$(printf '%s\n' "$2" | wc -l)"
}
count_floats() {
  # Listing NICs without read rights returns an empty list, not an error, so no node NICs at all
  # is a failed read, not zero floating IPs.
  timeout 300 az network nic list -g "$rg" -o json 2>>"$log_dir/floats.stderr" \
    | jq -er --arg t "$run_tag" --arg p "$name-" "$owned_nic"'
        [.[] | select(owned)] |
        if length == 0 then error("no node NICs visible") else [.[].ipConfigurations[] | select(.primary != true)] | length end' \
      2>>"$log_dir/floats.stderr"
}
in_cidrs() { # $1 IPv4 address, rest: CIDR blocks; true when one of them holds the address
  local ip=$1 c a b len
  local -a o base
  shift
  IFS=. read -ra o <<<"$ip"
  a=$(( (o[0] << 24) + (o[1] << 16) + (o[2] << 8) + o[3] ))
  for c in "$@"; do
    [[ "$c" =~ ^[0-9.]+(/[0-9]+)?$ ]] || continue
    len=32; [[ "$c" != */* ]] || len=${c#*/}
    IFS=. read -ra base <<<"${c%/*}"
    b=$(( (base[0] << 24) + (base[1] << 16) + (base[2] << 8) + base[3] ))
    [ $(( a >> (32 - len) )) != $(( b >> (32 - len) )) ] || return 0
  done
  return 1
}
# README, "Limiting which networks can reach the cluster": allow_cidrs doesn't block the virtual
# network, because Azure's own AllowVnetInBound rule lets it in. The runner VM is in the cluster's
# virtual network and outside allow_cidrs, so it must be able to connect. If the provider ever adds
# a deny rule, this check fails: the expected result and the README then change together.
check_network_access() {
  local ip self rule log="$log_dir/network-access.txt" try code
  local -a cidrs
  [ "$auth" = msi ] || return 0   # a GitHub-hosted runner isn't on the virtual network
  az_fresh
  if ! ip=$(timeout 300 az network nic list -g "$rg" -o json 2>>"$log" \
      | jq -er --arg t "$run_tag" --arg p "$name-" "$owned_nic"'
          [.[] | select(owned) | .ipConfigurations[] | select(.primary == true) | .privateIPAddress] | first // empty' 2>>"$log") \
    || ! rule=$(timeout 300 az network nsg list -g "$rg" -o json 2>>"$log" \
      | jq -er --arg p "$name-" '
          [.[] | select(.name | startswith($p)) | .securityRules[]
           | select(.name == "AllowRestAPI" and .access == "Allow") | .sourceAddressPrefixes[], (.sourceAddressPrefix // empty)]
          | if length == 0 then error("no AllowRestAPI rule") else join(" ") end' 2>>"$log") \
    || ! self=$(ip -4 route get "$ip" 2>>"$log" | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1) || [ -z "$self" ]; then
    step network-access "FAILED (could not be read)"; result=1; return
  fi
  read -ra cidrs <<<"$rule"
  echo "runner $self, node $ip, allowed: $rule" >>"$log"
  if [[ " $rule " == *" * "* || " $rule " == *" VirtualNetwork "* ]] || in_cidrs "$self" "${cidrs[@]}"; then
    step network-access "FAILED (the runner is inside allow_cidrs)"; result=1; return
  fi
  for try in 1 2 3; do
    [ "$try" = 1 ] || sleep 10
    # Any HTTP answer is a connection. No credentials are sent, so the certificate isn't checked.
    curl -sk --noproxy '*' -m 10 -o /dev/null "https://$ip:8000/v1/version"; code=$?
    echo "try $try: curl exit $code" >>"$log"
    [ "$code" != 0 ] || { step network-access "ok (reachable from outside allow_cidrs, as documented)"; return; }
  done
  step network-access "FAILED (no connection)"; result=1
}
# The rights that only the wrapper's own tools use, checked as the deployer. The apply's watch never
# fails an apply that worked and hides refused calls, so a missing right shows only here.
check_tools() {
  local vms vm ws n=0 try f found=0 start
  az_fresh
  # The second file is there only when the create was made twice.
  if grep -q -s -E '\(local-exec\):.*(node VMs: [0-9]+ created|provisioner VM created|provisioner: )' "$log_dir"/{,nexus-retry-}apply.stdout; then
    step apply-watch ok
  else
    step apply-watch "FAILED (no VM or provisioner line)"; result=1
  fi

  # The watch reads boot logs only when a hook is wired, and this run wires none.
  : >"$work/boot-logs.stderr"
  vms=$(node_vm_ids | cut -f1)
  for vm in $vms; do
    for try in 1 2 3; do
      [ "$try" = 1 ] || sleep 20
      [ -n "$(timeout 120 az vm boot-diagnostics get-boot-log-uris -g "$rg" -n "$vm" \
        --query serialConsoleLogBlobUri -o tsv 2>>"$work/boot-logs.stderr")" ] && { n=$((n + 1)); break; }
    done
  done
  if [ -n "$vms" ] && [ "$n" = "$(printf '%s\n' "$vms" | wc -l)" ]; then
    step boot-logs "ok ($n node VMs)"
  else
    step boot-logs "FAILED (see boot-logs.stderr)"; result=1
  fi

  # The lookup and the query of tools/get-provisioner-log.sh, without the az extension it installs.
  # Rows can take minutes to arrive, so no rows passes. The create makes the table, so a missing one fails.
  # The log service has refused a deployer whose role was assigned 13 minutes earlier, so ask for 10 minutes.
  : >"$work/provisioner-log.stderr"
  start=$(date +%s)
  for try in {1..21}; do
    [ "$try" = 1 ] || { sleep 30; az_fresh; }
    ws=$(timeout 120 az monitor log-analytics workspace list -g "$rg" \
      --query "[?ends_with(name, '-logs')] | [0].customerId" -o tsv 2>>"$work/provisioner-log.stderr") && [ -n "$ws" ] \
      || { echo "no workspace listed" >>"$work/provisioner-log.stderr"; continue; }
    timeout 120 az rest --method post --resource https://api.loganalytics.io \
      --url "https://api.loganalytics.io/v1/workspaces/$ws/query" \
      --body '{"query": "QumuloProvisioner_CL | sort by TimeGenerated asc | project RawData"}' \
      >/dev/null 2>>"$work/provisioner-log.stderr" && { found=1; break; }
  done
  if [ "$found" = 1 ] && [ "$try" = 1 ]; then
    step provisioner-log ok
  elif [ "$found" = 1 ]; then
    # The run's scan for refused calls reads this file, and these refusals were not a missing right.
    echo "$((try - 1)) earlier tries failed, then ok" >"$work/provisioner-log.stderr"
    step provisioner-log "ok (after $(( $(date +%s) - start )) s, try $try)"
  else
    step provisioner-log "FAILED (see provisioner-log.stderr)"; result=1
  fi

  # A boot log's address carries a SAS token in its query string, which an az error could repeat.
  for f in boot-logs.stderr provisioner-log.stderr; do
    sed -E 's/\?[^[:space:]]*/?(withheld)/g; s/sig=[^[:space:]]*/sig=(withheld)/g' "$work/$f" >"$log_dir/$f"
    (cd "$log_dir" && sha256sum "$f") >>"$log_dir/MANIFEST.sha256"
  done
}
floats_failed=0
check_floats() { # $1 step label
  local got tries=0
  [ "$want_floats" -gt 0 ] || return 0
  # qfsd attaches them after formation; give it up to 15 minutes.
  while :; do
    az_fresh
    got=$(count_floats) || got=error
    [ "$got" = "$want_floats" ] && { step floats "ok ($got attached after $1)"; return 0; }
    tries=$((tries + 1)); [ "$tries" -ge 30 ] && break
    sleep 30
  done
  step floats "FAILED after $1 ($got attached, want $want_floats)"; result=1; floats_failed=1
}
# --- Private endpoints and their DNS ---------------------------------------------------------------
endpoint_rows() { # one line for each storage account, vault or store that has to have an endpoint, tab-separated:
  # service, state, and with state Approved the endpoint's group and name, its host name and its address
  local g targets="" endpoints="" nics=""
  for g in "$rg" ${storage_rg:+"$storage_rg"}; do
    targets+=$(az_short resource list -g "$g" --query "[?tags.ci_run=='$run_tag'].id" -o json) \
      && endpoints+=$(az_short network private-endpoint list -g "$g" -o json) \
      && nics+=$(az_short network nic list -g "$g" -o json) || return 1
  done
  # The NIC knows its name and address whoever writes the DNS records; the endpoint itself shows them
  # only as long as it has no zone group. Azure's ids differ in case between listings.
  # An endpoint of this run whose target is not listed means that the first listing lags behind.
  # shellcheck disable=SC2016  # a jq program
  jq -nr --arg t "$run_tag" --slurpfile targets <(echo "$targets") --slurpfile endpoints <(echo "$endpoints") --slurpfile nics <(echo "$nics") '
    def service: split("/") | if length != 9 then empty else {
      "microsoft.storage/storageaccounts": "storage", "microsoft.keyvault/vaults": "keyvault",
      "microsoft.appconfiguration/configurationstores": "appconfig"}[.[6:8] | join("/")] // empty end;
    def target: .privateLinkServiceConnections[0].privateLinkServiceId // "" | ascii_downcase;
    ($targets | add | map(ascii_downcase | {id: ., service: service}) | map(select(.service | IN($ARGS.positional[])))) as $want
    | ($endpoints | add) as $all
    | ($want[] | . as $w | [$all[] | select(target == $w.id)]
        | if length != 1 then [$w.service, "\(length) endpoints"]
          elif .[0].privateLinkServiceConnections[0].privateLinkServiceConnectionState.status != "Approved" then [$w.service, "not approved"]
          else .[0] as $e
          | [$nics | add | .[] | select((.id | ascii_downcase) == ($e.networkInterfaces[0].id // "" | ascii_downcase))
             | .ipConfigurations[] | select((.privateIPAddressVersion // "IPv4") == "IPv4")] as $ip
          | [$w.service, "Approved", ($e.id | split("/")[4]), $e.name,
             $ip[0].privateLinkConnectionProperties.fqdns[0] // "-", $ip[0].privateIPAddress // "-"]
          end),
      ($all[] | select(.tags.ci_run == $t and (target | IN($want[].id) | not)) | ["unknown", "target not listed"])
    | @tsv' --args "${pe_services[@]}" 2>>"$log_dir/$az_log"
}
private_dns_state() { # sets why, empty when all is well, and count, the number of endpoints
  local rows service state g endpoint fqdn ip zone groups got ready=1
  why="could not be read"
  rows=$(endpoint_rows) || return
  { date -u +%H:%M:%S; printf '%s\n' "$rows"; } >>"$log_dir/private-dns.txt"
  # A listing without read rights comes back empty, so each service must show something, and each
  # endpoint its NIC.
  for service in "${pe_services[@]}"; do grep -q "^$service"$'\t' <<<"$rows" || return; done
  ! grep -q $'\t-\(\t\|$\)' <<<"$rows" || return
  count=$(wc -l <<<"$rows")
  why="an endpoint is missing or not approved"
  [ "$(cut -f2 <<<"$rows" | sort -u)" = Approved ] || return
  while IFS=$'\t' read -r service state g endpoint fqdn ip; do
    # In these zones the provider has Azure write the record, through a zone group on the endpoint.
    zone=$(tfvar "private_link_${service}_dns_zone_id")
    [ -n "$zone" ] || continue
    why="could not be read"
    groups=$(az_short network private-endpoint dns-zone-group list -g "$g" --endpoint-name "$endpoint" -o json </dev/null) || return
    why="a DNS zone group is missing or not ready"
    # shellcheck disable=SC2016  # a jq program
    jq -e --arg z "$zone" 'any(.[]; .provisioningState == "Succeeded"
      and any(.privateDnsZoneConfigs[]?; (.privateDnsZoneId | ascii_downcase) == ($z | ascii_downcase)))' <<<"$groups" >/dev/null 2>>"$log_dir/$az_log" || return
  done <<<"$rows"
  why=""
  [ "$auth" = msi ] || return 0   # a GitHub-hosted runner isn't on the virtual network
  while IFS=$'\t' read -r service state g endpoint fqdn ip; do
    got=$(timeout -k 5 10 getent ahostsv4 "$fqdn" </dev/null | awk '{ print $1 }' | sort -u | paste -s -d ' ')
    echo "$fqdn: ${got:-no answer}, want $ip" >>"$log_dir/private-dns.txt"
    [ "$got" = "$ip" ] || ready=0
  done <<<"$rows"
  [ "$ready" = 1 ] || why=$unresolved
}
check_private_dns() { # $1 step label
  local az_log=private-dns.stderr unresolved="a name does not resolve to its endpoint" why count end tries=0 names="names resolve to them"
  [ "${#pe_services[@]}" -gt 0 ] || return 0
  # Azure's lists lag, so give them 2 minutes. A name gets 10 minutes, all in all: its record and link
  # take time to work, and the runner may have kept an earlier answer.
  end=$(( $(date +%s) + 600 ))
  while :; do
    az_fresh
    private_dns_state
    if [ -z "$why" ]; then
      [ "$auth" = msi ] || names="names not checked"
      step private-dns "ok ($count endpoints approved, $names, after $1)"; return
    fi
    echo "$why" >>"$log_dir/private-dns.txt"
    if [ "$why" = "$unresolved" ]; then tries=0; else tries=$((tries + 1)); fi
    [ "$tries" -lt 7 ] && [ "$(date +%s)" -lt "$end" ] || break
    sleep 20
  done
  step private-dns "FAILED after $1 ($why; see private-dns.txt)"; result=1
}
hold_floats() { # $1 minutes
  local end got low="$want_floats" errors=0
  end=$(( $(date +%s) + $1 * 60 ))
  while [ "$(date +%s)" -lt "$end" ]; do
    az_fresh
    if got=$(count_floats) && [[ "$got" =~ ^[0-9]+$ ]]; then
      echo "$(date -u +%H:%M:%S) $got" >>"$log_dir/hold.log"
      [ "$got" -lt "$low" ] && low=$got
    else
      errors=$((errors + 1)); echo "$(date -u +%H:%M:%S) error" >>"$log_dir/hold.log"
    fi
    sleep 30
  done
  if [ "$low" = "$want_floats" ] && [ "$errors" -lt 5 ]; then
    step hold "ok ($1 min, $want_floats floating IPs throughout)"
  else
    step hold "FAILED (lowest count $low, $errors failed reads; see hold.log)"; result=1; floats_failed=1
  fi
}
float_reattach() {
  local pick nic cfg t0 got tries=0
  [ "$want_floats" -gt 0 ] || { step float-reattach "skipped (no floating IPs)"; return; }
  az_fresh
  pick=$(timeout 300 az network nic list -g "$rg" -o json 2>>"$log_dir/float-reattach.log" \
    | jq -r --arg t "$run_tag" --arg p "$name-" "$owned_nic"'
        [.[] | select(owned) | .name as $n | .ipConfigurations[] | select(.primary != true) | "\($n) \(.name)"] | first // empty')
  read -r nic cfg <<<"$pick"
  if [ -z "$nic" ] || [ -z "$cfg" ]; then step float-reattach "FAILED (no floating IP found on this run's node NICs)"; result=1; return; fi
  echo "$(date -u +%H:%M:%S) deleting $cfg from $nic" >>"$log_dir/float-reattach.log"
  if ! timeout 600 az network nic ip-config delete -g "$rg" --nic-name "$nic" -n "$cfg" >>"$log_dir/float-reattach.log" 2>&1; then
    step float-reattach "FAILED (could not delete a floating IP; see float-reattach.log)"; result=1; return
  fi
  t0=$(date +%s)
  while :; do
    sleep 15
    az_fresh
    got=$(count_floats) || got=error
    [ "$got" = "$want_floats" ] && { step float-reattach "ok (put back after $(( $(date +%s) - t0 )) s)"; return; }
    tries=$((tries + 1)); [ "$tries" -ge 80 ] && break
  done
  step float-reattach "FAILED (not put back within 20 min; $got attached)"; result=1; floats_failed=1
}

# --- The apply lock -----------------------------------------------------------------------------
# The renewer keeps its own az login (its own config directory), so it never races the script's
# own az calls and can log in again on its own schedule.
lease_id="" renewer="" lock_lost="$work/lock.lost" cleaning_up="$work/cleaning-up"
lock_az() { # az storage blob <args> against ci-lock in the backend's account, as the renewer's login
  AZURE_CONFIG_DIR="$work/azure-lock" timeout 60 az storage blob "$@" \
    --account-name "$lock_account" --container-name ci-lock --auth-mode login --only-show-errors
}
lock_login() { mkdir -p "$work/azure-lock" && ( export AZURE_CONFIG_DIR="$work/azure-lock"; az_login ); }
lock_check() { # outside cleanup, a lost lock stops the run: the trap destroys and reports not tested
  [ "$tf_session" = 0 ] && [ -f "$lock_lost" ] || return 0
  step lock "LOST (no renewal for 45 s; stopping and destroying)"; result=3; exit
}
acquire_lock() {
  local end t
  lock_login >>"$log_dir/lock.log" 2>&1 || return 1
  : >"$work/empty"
  # Create the blob only if it is missing; an existing blob makes this fail, which is fine.
  lock_az upload -n apply -f "$work/empty" --if-none-match '*' >>"$log_dir/lock.log" 2>&1 || true
  end=$(( $(date +%s) + wait_lock * 60 ))
  while :; do
    lease_id=$(lock_az lease acquire -b apply --lease-duration 60 -o tsv 2>>"$log_dir/lock.log") || lease_id=""
    [[ "$lease_id" =~ ^[0-9a-fA-F-]{36}$ ]] && break
    lease_id=""
    [ "$(date +%s)" -lt "$end" ] || return 1
    sleep 15
  done
  echo "$(date -u +%H:%M:%S) acquired" >>"$log_dir/lock.log"
  lock_az metadata update -n apply --lease-id "$lease_id" --metadata "holder=$run_tag" "since=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    >>"$log_dir/lock.log" 2>&1 || echo "$(date -u +%H:%M:%S) could not write the holder" >>"$log_dir/lock.log"
  local parent=$$
  ( s=""
    trap '[ -n "$s" ] && kill "$s" 2>/dev/null; exit 0' TERM
    last_ok=$(date +%s) login_at=$(date +%s)
    while kill -0 "$parent" 2>/dev/null; do
      sleep 15 & s=$!; wait "$s"
      if [ "$auth" = oidc ] && [ $(( $(date +%s) - login_at )) -ge 2400 ]; then
        lock_login && login_at=$(date +%s)
      fi
      if lock_az lease renew -b apply --lease-id "$lease_id"; then
        last_ok=$(date +%s)
      elif [ $(( $(date +%s) - last_ok )) -ge 45 ]; then
        echo "$(date -u +%H:%M:%S) lost" ; : >"$lock_lost"
        # Stop the apply or plan in progress (a direct child of the script); the script then sees the
        # flag and destroys. The cleanup's own destroy must go on. It is a direct child too: setsid
        # does not fork here, Terraform just takes its place. So finish leaves a file to say so.
        [ -f "$cleaning_up" ] || pkill -INT -P "$parent" -x terraform
        exit 0
      fi
    done ) </dev/null >>"$log_dir/lock.log" 2>&1 &
  renewer=$!
}
release_lock() {
  [ -n "$lease_id" ] || return 0
  [ -n "$renewer" ] && { kill "$renewer" 2>/dev/null; wait "$renewer" 2>/dev/null; }
  renewer=""
  [ -f "$lock_lost" ] && return 0
  if lock_az lease release -b apply --lease-id "$lease_id" >>"$log_dir/lock.log" 2>&1; then
    echo "$(date -u +%H:%M:%S) released" >>"$log_dir/lock.log"
  else
    echo "$(date -u +%H:%M:%S) release failed; the lease lapses within 60 s" >>"$log_dir/lock.log"
  fi
}

# --- Lifecycle ----------------------------------------------------------------------------------
if ! acquire_lock; then
  step lock "FAILED (not had within $wait_lock min)"; result=3; exit
fi
step lock ok

if ! tf init init -no-color -backend-config="$work/backend.hcl"; then
  step init FAILED; result=3; exit
fi
step init ok

if ! tf_plan plan -no-color "${vars[@]}" -out="$work/create.tfplan"; then
  # Another run holding this state is a setup problem, not a verdict on the wrapper.
  if lock_error plan; then step plan "FAILED (state locked)"; result=3; else step plan FAILED; result=1; fi
  exit
fi
step plan ok

applied=1
if ! tf apply apply -no-color -auto-approve "$work/create.tfplan"; then
  # Not the saved plan again: the apply may have written state, and then Terraform calls it stale.
  if ! nexus_refused_create || ! { sleep 60; tf nexus-retry-apply apply -no-color -auto-approve "${vars[@]}"; }; then
    step apply FAILED; result=1; exit
  fi
fi
step apply ok
check_floats create
check_encryption_key create
[ -z "$start_nodes" ] || { az_fresh; check_node_tags start start-shared "$start_nodes"; }
[ "$protect" = 0 ] || check_locked create
check_private_dns create
check_network_access
check_tools

tf_plan replan -no-color -detailed-exitcode "${vars[@]}"; rc=$?
case "$rc" in
  0) step replan "ok (no changes)" ;;
  2) step replan "FAILED (changes after a fresh apply)"; result=1 ;;
  *) step replan FAILED; result=1 ;;
esac

# A tag edit exercises tag updates, lock reads and disk-encryption-set reads.
write_vars 'ci_step      = "tag-edit"'
if tf tagedit apply -no-color -auto-approve "${vars[@]}"; then
  step tag-edit ok
  check_private_dns tag-edit
else
  step tag-edit FAILED; result=1
fi

# Each step writes one change to step.tfvars (which outranks the run's own file), applies it,
# re-plans, and checks the floating IPs. Logs and the replace trigger carry the step's position,
# so a step given twice gets its own logs and really applies twice.
i=0
for st in "${steps[@]}"; do
  i=$((i + 1))
  # A floating-IP shortfall is recorded but does not stop the remaining steps; anything else does.
  [ "$result" = 0 ] || [ "$floats_failed" = 1 ] || break
  n="${st//[=,]/-}"
  # The tripwire takes plain log names only: lowercase letters, digits, "." and "-".
  log="step$i-$n"; log=${log,,}; log=${log//_/-}
  case "$st" in
    hold=*) hold_floats "${st#hold=}"; continue ;;
    float-reattach) float_reattach; continue ;;
    ns-vm-type=*) [ -n "$search_rg" ] || { step "$n" "skipped (NeuralSearch is off)"; continue; } ;;
  esac
  case "$st" in
    replace)
      sed -i '/^node_replacement_when_changed *=/d' "$work/step.tfvars"
      echo "node_replacement_when_changed = \"$run_tag-$i\"" >>"$work/step.tfvars" ;;
    rotate-ssh-key)
      # A new key replaces the NeuralSearch VM, and the provider refuses that while the VM is protected.
      if [ "$protect" = 1 ] && [ -n "$search_rg" ]; then
        protection_off "$log-protection-off"
        [ "$unlocked" = 1 ] || break
      fi
      az_fresh
      vms_before=$(node_vm_ids)
      sed -i '/^ssh_public_key_id *=/d' "$work/step.tfvars"
      echo "ssh_public_key_id = \"$LP_ROTATE_SSH_KEY_ID\"" >>"$work/step.tfvars" ;;
    node-tags)
      az_fresh
      vms_before=$(node_vm_ids)
      window=shared
      write_vars ""
      sed -i '/^node_tags *=/d' "$work/step.tfvars"
      node_tags_line node >>"$work/step.tfvars" ;;
    vm-type=*)
      az_fresh
      vms_before=$(vm_sizes "$rg" -node-)
      [ -z "$search_rg" ] || search_before=$(vm_sizes "$search_rg" -search)
      sed -i '/^vm_type *=/d' "$work/step.tfvars"
      echo "vm_type = \"${st#*=}\"" >>"$work/step.tfvars" ;;
    ns-vm-type=*)
      az_fresh
      vms_before=$(vm_sizes "$search_rg" -search)
      nodes_before=$(vm_sizes "$rg" -node-)
      sed -i '/^ns_vm_type *=/d' "$work/step.tfvars"
      echo "ns_vm_type = \"${st#*=}\"" >>"$work/step.tfvars" ;;
    *)
      for kv in ${st//,zones=/ zones=}; do
        case "$kv" in
          nodes=*) sed -i '/^node_count *=/d' "$work/step.tfvars"; echo "node_count = ${kv#nodes=}" >>"$work/step.tfvars" ;;
          zones=*) z=${kv#zones=}; sed -i '/^availability_zones *=/d' "$work/step.tfvars"
                   echo "availability_zones = [\"${z//,/\", \"}\"]" >>"$work/step.tfvars" ;;
        esac
      done ;;
  esac
  if tf "$log" apply -no-color -auto-approve "${vars[@]}"; then
    step "$n" ok
    tf_plan "$log-replan" -no-color -detailed-exitcode "${vars[@]}"; rc=$?
    if [ "$rc" = 0 ]; then step replan "ok (no changes)"; else step replan "FAILED after $n"; result=1; fi
    check_floats "$n"
    check_encryption_key "$n"
    check_private_dns "$n"
    if [ "$unlocked" = 1 ]; then   # it was turned off for this step
      unlocked=0
      if set_protection true "$log-protection-on"; then check_locked "$n"
      else step protection "FAILED (could not be turned on again after $n)"; result=1; fi
    elif [ "$protect" = 1 ]; then check_locked "$n"
    fi
    case "$st" in
      vm-type=*)
        az_fresh; check_resize "$st" "$vms_before" "$(vm_sizes "$rg" -node-)"
        if [ -n "$search_rg" ]; then
          search_after=$(vm_sizes "$search_rg" -search)
          if [ -n "$search_before" ] && [ "$search_before" = "$search_after" ]; then
            step search-vm "ok (untouched by $n)"
          else
            step search-vm "FAILED (see resize-vms.txt)"; result=1
            printf 'NeuralSearch VM, %s\nbefore:\n%s\nafter:\n%s\n' "$st" "$search_before" "$search_after" >>"$log_dir/resize-vms.txt"
          fi
        fi ;;
      ns-vm-type=*) az_fresh; check_resize "$st" "$vms_before" "$(vm_sizes "$search_rg" -search)" "$nodes_before" "$(vm_sizes "$rg" -node-)" ;;
    esac
    [ "$st" != node-tags ] || { az_fresh; check_step_node_tags "$vms_before" "$(node_vm_ids)"; }
    if [ "$st" = rotate-ssh-key ]; then
      az_fresh
      vms_after=$(node_vm_ids)
      if [ -n "$vms_before" ] && [ "$vms_before" = "$vms_after" ]; then
        step rotation "ok (no node replaced: $(printf '%s\n' "$vms_after" | wc -l) VMs unchanged)"
      else
        step rotation "FAILED (node VMs changed or could not be listed)"; result=1
        printf 'before:\n%s\nafter:\n%s\n' "$vms_before" "$vms_after" >"$log_dir/rotation-vms.txt"
      fi
    fi
  else
    step "$n" FAILED; result=1
  fi
done

# Protection goes off with an apply of its own, as the wrapper's README tells people to do it. Only when
# all went well: after a failure this apply would try the failed change again, so finish deletes the locks.
[ "$protect" = 0 ] || [ "$result" != 0 ] || protection_off protection-off

completed=1
exit  # the EXIT trap destroys, checks for leftovers and reports
}
main "$@"; exit
