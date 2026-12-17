#!/usr/bin/env bash
# Least-privilege lifecycle test for the Azure wrapper: deploy one cluster as the deployer, re-plan,
# edit tags, destroy, and check nothing is left. The same script serves every lane (managed identity
# on a runner VM, or GitHub OIDC). Run it from a trusted copy (the default branch), never from the
# ref under test, so a change under test cannot edit its own verdict.
#
# Run under env -i with only what it needs, so no operator login or profile leaks in:
#
#   env -i PATH=/usr/local/bin:/usr/bin:/bin \
#     LP_TFVARS="..."     layer 1's runner_tfvars output (no secrets: the password is a vault reference)
#     LP_BACKEND="..."    layer 1's runs_backend_hcl output (storage location only, no auth keys)
#     ARM_CLIENT_ID=... ARM_TENANT_ID=... ARM_SUBSCRIPTION_ID=...      the deployer
#     [OIDC lane only] ACTIONS_ID_TOKEN_REQUEST_URL=... ACTIONS_ID_TOKEN_REQUEST_TOKEN=...
#     bash lifecycle.sh --auth msi|oidc --ref <40-hex commit> --run-id <n> --attempt <n> \
#                       --log-dir <dir> --owner <tag value> [--provider-version X.Y.Z] [--repo <url>]
#                       [--step <change>]...
#   Each --step applies one change after the tag edit, in order, and re-plans after it:
#     nodes=N          node_count N (1 or 3-24): a scale, or part of a replacement with zones=
#     zones=1,2,3      availability_zones (a full replacement)
#     nodes=N,zones=Z  both in one apply (one replacement)
#     replace          the wrapper's replace trigger (rebuild every node)
#     rotate-ssh-key   set ssh_public_key_id to $LP_ROTATE_SSH_KEY_ID (an Azure SSH key resource);
#                      must update in place: fails if any node VM is replaced
#     hold=M           keep the cluster up M minutes (1-60), counting floating IPs every 30 s; fails
#                      if any count falls short. An admin can change the grants meanwhile (e.g. move
#                      the deployment onto shared role definitions) and the later steps run under them
#     float-reattach   delete one floating IP from a node NIC and require qfsd to put it back within
#                      20 minutes: proves the node identity's Cluster Node rights now, not just at create
#   After create and after every step, the floating IPs attached to the node NICs are counted and
#   must equal floating_ip_count: qfsd moves them with the node identity at run time, so a missing
#   Cluster Node grant shows up there, not in Terraform's logs.
#
# Afterwards the caller scans every *.tf.log and *.stderr in the log directory with the tripwire
# (ci/tripwire/scan.sh); a hit fails the run even when this script passed. MANIFEST.sha256 in the log
# directory holds each log's digest taken the moment its step ended; verify it before scanning.
#
# Stdout: one line per step and final RESULT lines. Everything else goes to the log directory.
# Exit: 0 pass; 1 fail (the wrapper or its grants); 3 not tested (setup or infrastructure);
# 4 leak (something was left behind, or the check could not run; reported over any other result).
# A SIGKILL (for example a CI runner's final kill after a cancel) skips cleanup entirely; the
# scheduled sweep is what catches that case.
#
# Known limit: the wrapper code under test runs as the same user, with the deployer's rights. The
# script keeps inputs, logs and tool config out of the checkout and hashes each log as its step ends,
# which defeats accidental and casual interference, not a determined attacker. That is why only
# reviewed refs (release tags, main, or a PR a reviewer approved) are ever passed in.
set -uo pipefail

repo="https://github.com/Qumulo/qumulo-terraform-azure.git"
auth="" ref="" run_id="" attempt="" log_dir="" owner="" provider_version=""
steps=()

die() { echo "lifecycle: $*" >&2; exit 3; }
while [ $# -gt 0 ]; do
  case "$1" in
    --auth) auth=$2; shift 2 ;;
    --ref) ref=$2; shift 2 ;;
    --run-id) run_id=$2; shift 2 ;;
    --attempt) attempt=$2; shift 2 ;;
    --log-dir) log_dir=$2; shift 2 ;;
    --owner) owner=$2; shift 2 ;;
    --provider-version) provider_version=$2; shift 2 ;;
    --repo) repo=$2; shift 2 ;;
    --step) steps+=("$2"); shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done

# Inputs are checked before anything runs; none is interpolated anywhere unchecked.
[[ "$auth" =~ ^(msi|oidc)$ ]] || die "--auth must be msi or oidc"
[[ "$ref" =~ ^[0-9a-f]{40}$ ]] || die "--ref must be a full 40-character commit hash"
[[ "$run_id" =~ ^[0-9]{1,20}$ ]] || die "--run-id must be digits"
[[ "$attempt" =~ ^[0-9]{1,3}$ ]] || die "--attempt must be digits"
[[ "$owner" =~ ^[a-z0-9._-]{1,64}$ ]] || die "--owner must be a lowercase tag value"
[ -z "$provider_version" ] || [[ "$provider_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "--provider-version must be X.Y.Z"
for st in "${steps[@]}"; do
  [[ "$st" =~ ^(replace|rotate-ssh-key|float-reattach|hold=([1-9]|[1-5][0-9]|60)|nodes=(1|[3-9]|1[0-9]|2[0-4])|zones=[1-3](,[1-3]){0,2}|nodes=(1|[3-9]|1[0-9]|2[0-4]),zones=[1-3](,[1-3]){0,2})$ ]] \
    || die "--step must be replace, rotate-ssh-key, hold=M, float-reattach, nodes=N, zones=Z or nodes=N,zones=Z (got $st)"
  if [ "$st" = rotate-ssh-key ]; then
    [[ "${LP_ROTATE_SSH_KEY_ID:-}" =~ ^/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[A-Za-z0-9._()-]+/providers/Microsoft\.Compute/sshPublicKeys/[A-Za-z0-9._-]+$ ]] \
      || die "--step rotate-ssh-key needs LP_ROTATE_SSH_KEY_ID set to an Azure SSH key resource ID"
  fi
done
[[ "$repo" =~ ^https://github\.com/Qumulo/qumulo-terraform-azure(\.git)?$ ]] || die "--repo must be the Azure wrapper"
[ -n "$log_dir" ] || die "--log-dir is required"
[ -n "${LP_TFVARS:-}" ] || die "LP_TFVARS is empty"
[ -n "${LP_BACKEND:-}" ] || die "LP_BACKEND is empty"
# The script owns the backend's key and authentication; LP_BACKEND carries only the storage location.
if printf '%s\n' "$LP_BACKEND" | grep -E -q '^[[:space:]]*(key|use_msi|use_oidc|use_cli|client_id|tenant_id|subscription_id)[[:space:]]*='; then
  die "LP_BACKEND must not set key or authentication settings"
fi
[[ "${ARM_CLIENT_ID:-}" =~ ^[0-9a-f-]{36}$ ]] && [[ "${ARM_TENANT_ID:-}" =~ ^[0-9a-f-]{36}$ ]] && [[ "${ARM_SUBSCRIPTION_ID:-}" =~ ^[0-9a-f-]{36}$ ]] \
  || die "ARM_CLIENT_ID, ARM_TENANT_ID and ARM_SUBSCRIPTION_ID must be GUIDs"
if [ "$auth" = oidc ]; then
  [ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] && [ -n "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ] \
    || die "--auth oidc needs ACTIONS_ID_TOKEN_REQUEST_URL and ACTIONS_ID_TOKEN_REQUEST_TOKEN (a job with id-token: write)"
fi
for tool in git terraform az jq curl sha256sum; do command -v "$tool" >/dev/null || die "$tool is not installed"; done

umask 077
mkdir -p "$log_dir" || die "cannot create $log_dir"
log_dir=$(cd "$log_dir" && pwd)
work=$(mktemp -d) || die "mktemp failed"
# Logs are written to a directory the wrapper cannot predict, then moved out and hashed per step.
scratch_logs=$(mktemp -d "$work/l.XXXXXXXXXX") || die "mktemp failed"

# Tool configuration lives in the run's own directory, never a shared or operator one.
export HOME="$work/home" AZURE_CONFIG_DIR="$work/azure" TF_CLI_CONFIG_FILE="$work/terraformrc"
export TF_PLUGIN_CACHE_DIR="$work/plugins" TF_IN_AUTOMATION=1 TF_INPUT=0 CHECKPOINT_DISABLE=1
mkdir -p "$HOME" "$AZURE_CONFIG_DIR" "$TF_PLUGIN_CACHE_DIR"
: >"$TF_CLI_CONFIG_FILE"

# Per-run name: "lp" + run id in base 36 + "-" + attempt. The wrapper allows 15 characters.
b36() { local n=$1 d=0123456789abcdefghijklmnopqrstuvwxyz s=""; while [ "$n" -gt 0 ]; do s="${d:n%36:1}$s"; n=$((n / 36)); done; echo "${s:-0}"; }
name="lp$(b36 "$run_id")-$attempt"
[ "${#name}" -le 15 ] || die "deployment name $name is longer than 15 characters"
run_tag="${run_id}-${attempt}"   # ci_run carries the attempt, so a retry never inherits an earlier attempt's leftovers
state_key="lp/azure/${run_tag}.tfstate"
created=$(date -u +%Y-%m-%dT%H:%M:%SZ)

step() { printf '%-12s %s\n' "$1" "$2"; }
result=0    # 0 pass, 1 fail, 3 not tested
applied=0   # set before the first apply, so the destroy runs whatever happens next
refresher=""

# --- Login -------------------------------------------------------------------------------------
export AZURE_CLIENT_ID="$ARM_CLIENT_ID" AZURE_TENANT_ID="$ARM_TENANT_ID" ARM_USE_AZUREAD=true
token_file="$work/oidc.token"
fetch_oidc() { # write a fresh GitHub OIDC token for Entra ID to $token_file; never printed
  local t
  t=$(curl -fsS -H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
        "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=api://AzureADTokenExchange" | jq -r .value) || return 1
  [ -n "$t" ] && [ "$t" != null ] || return 1
  printf '%s' "$t" >"$token_file.new" && mv "$token_file.new" "$token_file"
}
az_login() {
  if [ "$auth" = msi ]; then
    az login --identity --client-id "$ARM_CLIENT_ID" --allow-no-subscriptions
  else
    fetch_oidc && az login --service-principal -u "$ARM_CLIENT_ID" --tenant "$ARM_TENANT_ID" \
      --federated-token "$(cat "$token_file")" --allow-no-subscriptions
  fi
}
if [ "$auth" = msi ]; then
  export ARM_USE_MSI=true AZURE_TOKEN_CREDENTIALS=ManagedIdentityCredential
else
  # azurerm reads ARM_OIDC_TOKEN_FILE_PATH; the qumulo provider and azapi (azidentity) read
  # AZURE_FEDERATED_TOKEN_FILE. GitHub's tokens are short-lived, so a background loop keeps the
  # file fresh for the whole run.
  export ARM_USE_OIDC=true ARM_OIDC_TOKEN_FILE_PATH="$token_file" AZURE_FEDERATED_TOKEN_FILE="$token_file"
  export AZURE_TOKEN_CREDENTIALS=WorkloadIdentityCredential
fi
if ! az_login >"$log_dir/az-login.log" 2>&1 || ! az account set --subscription "$ARM_SUBSCRIPTION_ID" >>"$log_dir/az-login.log" 2>&1; then
  step login FAILED; echo "RESULT not-tested"; rm -rf "$work"; exit 3
fi
if [ "$auth" = oidc ]; then
  ( while sleep 240; do fetch_oidc || true; done ) &
  refresher=$!
fi
step login ok

# --- Wrapper checkout and run configuration ------------------------------------------------------
if ! { git -c advice.detachedHead=false clone --quiet --filter=blob:none "$repo" "$work/wrapper" \
       && git -C "$work/wrapper" -c advice.detachedHead=false checkout --quiet "$ref"; } >"$log_dir/clone.log" 2>&1; then
  step checkout FAILED; echo "RESULT not-tested"; [ -n "$refresher" ] && kill "$refresher"; rm -rf "$work"; exit 3
fi
step checkout "${ref:0:12}"
cd "$work/wrapper" || exit 3

# Variable files that come with the ref would be loaded automatically; the run's inputs are the
# only ones used. (A -var-file also outranks them, but a stray file could still set other variables.)
find . -maxdepth 1 \( -name '*.auto.tfvars' -o -name '*.auto.tfvars.json' -o -name 'terraform.tfvars' -o -name 'terraform.tfvars.json' \) -delete

# The repository's backend block names placeholder storage; an override takes the run's instead.
printf 'terraform {\n  backend "azurerm" {}\n}\n' >zz_ci_backend_override.tf
{
  printf '%s\n' "$LP_BACKEND"
  echo "key       = \"$state_key\""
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
  $1
}
EOF
  } >"$work/ci.tfvars"
}
write_vars ""
rg=$(sed -n 's/^[[:space:]]*resource_group_name[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$work/ci.tfvars" | head -1)
storage_rg=$(sed -n 's/^[[:space:]]*persistent_storage_resource_group[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$work/ci.tfvars" | head -1)
[[ "$rg" =~ ^[A-Za-z0-9._()-]{1,90}$ ]] || die "LP_TFVARS has no valid resource_group_name"
[ -z "$storage_rg" ] || [[ "$storage_rg" =~ ^[A-Za-z0-9._()-]{1,90}$ ]] || die "LP_TFVARS has an invalid persistent_storage_resource_group"

# One Terraform command: provider log and stderr per step, moved out of reach and hashed when it ends.
tf() { # $1 step name, rest: terraform arguments
  local s=$1 rc f; shift
  TF_LOG_PROVIDER=INFO TF_LOG_PATH="$scratch_logs/$s.tf.log" \
    terraform "$@" >"$scratch_logs/$s.stdout" 2>"$scratch_logs/$s.stderr"
  rc=$?
  for f in "$s.tf.log" "$s.stdout" "$s.stderr"; do
    [ -f "$scratch_logs/$f" ] || : >"$scratch_logs/$f"
    mv "$scratch_logs/$f" "$log_dir/$f" && (cd "$log_dir" && sha256sum "$f") >>"$log_dir/MANIFEST.sha256"
  done
  return "$rc"
}
vars=(-var-file="$work/ci.tfvars")
# Optional steps change one setting each through a second file, which outranks the first.
: >"$work/step.tfvars"
vars+=(-var-file="$work/step.tfvars")

# --- Destroy and leak check, whatever happened before ---------------------------------------------
leak=0
check_group() { # $1 resource group: anything tagged with this run attempt, or named for it
  local g=$1 left
  if ! left=$(az resource list -g "$g" \
        --query "[?tags.ci_run=='$run_tag' || name=='$name' || starts_with(name, '$name-')].[type, name]" \
        -o tsv 2>>"$log_dir/leftovers.stderr"); then
    step leftovers "UNKNOWN in $g (listing failed)"; leak=1; return
  fi
  if [ -n "$left" ]; then
    printf '%s\t%s\n' "$g" "$left" >>"$log_dir/leftovers.tsv"
    step leftovers "FOUND $(printf '%s\n' "$left" | wc -l) in $g (see leftovers.tsv)"; leak=1
  else
    step leftovers "none in $g"
  fi
}
finish() {
  # Cleanup must not be cut short: further INT and TERM are ignored from here on (terraform inherits
  # that, so the destroy completes). Only SIGKILL can stop it; the scheduled sweep covers that.
  trap '' INT TERM
  trap - EXIT
  if [ "$applied" = 1 ]; then
    if tf destroy destroy -auto-approve -no-color "${vars[@]}"; then
      step destroy ok
    elif tf destroy-retry destroy -auto-approve -no-color -refresh=false "${vars[@]}"; then
      step destroy "ok (retried without refresh)"
    else
      step destroy FAILED; [ "$result" = 0 ] && result=1
    fi
    # Re-login so the listing never runs on an expired token, then check both groups.
    az_login >>"$log_dir/az-login.log" 2>&1 || true
    check_group "$rg"
    [ -n "$storage_rg" ] && check_group "$storage_rg"
  fi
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
trap 'result=3; exit' INT TERM

# Floating IPs actually attached: secondary IP configurations across the cluster's node NICs.
want_floats=$(sed -n 's/^[[:space:]]*floating_ip_count[[:space:]]*=[[:space:]]*\([0-9]*\).*/\1/p' "$work/ci.tfvars" | tail -1)
want_floats=${want_floats:-3}   # the wrapper's default when the inputs leave it out
node_vm_ids() { # the cluster's node VMs as "name vmId", sorted; a replaced node gets a new vmId
  az vm list -g "$rg" --query "[?starts_with(name, '$name-') && contains(name, '-node-')].[name, vmId]" -o tsv 2>>"$log_dir/vms.stderr" | sort
}
count_floats() {
  # Listing NICs without read rights returns an empty list, not an error, so no node NICs at all
  # is a failed read, not zero floating IPs.
  az network nic list -g "$rg" -o json 2>>"$log_dir/floats.stderr" | jq -er --arg t "$run_tag" --arg p "$name-" \
    '[.[] | select(.tags.ci_run == $t or (.name | startswith($p)))] |
     if length == 0 then error("no node NICs visible") else [.[].ipConfigurations[] | select(.primary != true)] | length end' \
    2>>"$log_dir/floats.stderr"
}
check_floats() { # $1 step name
  local got tries=0
  [ "$want_floats" -gt 0 ] || return 0
  # qfsd attaches them after formation; give it up to 15 minutes.
  while :; do
    got=$(count_floats) || got=error
    [ "$got" = "$want_floats" ] && { step floats "ok ($got attached after $1)"; return 0; }
    tries=$((tries + 1)); [ "$tries" -ge 30 ] && break
    sleep 30
  done
  step floats "FAILED after $1 ($got attached, want $want_floats)"; result=1; floats_failed=1
}

hold_floats() { # $1 minutes
  local end got low="$want_floats" errors=0
  end=$(( $(date +%s) + $1 * 60 ))
  while [ "$(date +%s)" -lt "$end" ]; do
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
  pick=$(az network nic list -g "$rg" -o json 2>>"$log_dir/float-reattach.log" | jq -r --arg t "$run_tag" --arg p "$name-" \
    '[.[] | select(.tags.ci_run == $t or (.name | startswith($p))) | .name as $n | .ipConfigurations[] | select(.primary != true) | "\($n) \(.name)"] | first // empty')
  read -r nic cfg <<<"$pick"
  if [ -z "$nic" ] || [ -z "$cfg" ]; then step float-reattach "FAILED (no floating IP found)"; result=1; return; fi
  if ! az network nic ip-config delete -g "$rg" --nic-name "$nic" -n "$cfg" >>"$log_dir/float-reattach.log" 2>&1; then
    step float-reattach "FAILED (could not delete $cfg from $nic)"; result=1; return
  fi
  t0=$(date +%s)
  echo "$(date -u +%H:%M:%S) deleted $cfg from $nic" >>"$log_dir/float-reattach.log"
  while :; do
    sleep 15
    got=$(count_floats) || got=error
    [ "$got" = "$want_floats" ] && { step float-reattach "ok (put back after $(( $(date +%s) - t0 )) s)"; return; }
    tries=$((tries + 1)); [ "$tries" -ge 80 ] && break
  done
  step float-reattach "FAILED (not put back within 20 min; $got attached)"; result=1; floats_failed=1
}

# --- Lifecycle ----------------------------------------------------------------------------------
if ! tf init init -no-color -backend-config="$work/backend.hcl"; then
  step init FAILED; result=3; exit
fi
step init ok

if ! tf plan plan -no-color "${vars[@]}" -out="$work/create.tfplan"; then
  step plan FAILED; result=1; exit
fi
step plan ok

applied=1
if ! tf apply apply -no-color -auto-approve "$work/create.tfplan"; then
  step apply FAILED; result=1; exit
fi
step apply ok
check_floats create

tf replan plan -no-color -detailed-exitcode "${vars[@]}"; rc=$?
case "$rc" in
  0) step replan "ok (no changes)" ;;
  2) step replan "FAILED (changes after a fresh apply)"; result=1 ;;
  *) step replan FAILED; result=1 ;;
esac

# A tag edit exercises tag updates, lock reads and disk-encryption-set reads.
write_vars 'ci_step      = "tag-edit"'
if tf tagedit apply -no-color -auto-approve "${vars[@]}"; then
  step tag-edit ok
else
  step tag-edit FAILED; result=1
fi

# Each step writes one change to step.tfvars (which outranks the run's own file), applies it,
# re-plans, and checks the floating IPs.
floats_failed=${floats_failed:-0}
for st in "${steps[@]}"; do
  # A floating-IP shortfall is recorded but does not stop the remaining steps; anything else does.
  [ "$result" = 0 ] || [ "$floats_failed" = 1 ] || break
  n="${st//[=,]/-}"
  case "$st" in
    hold=*) hold_floats "${st#hold=}"; continue ;;
    float-reattach) float_reattach; continue ;;
  esac
  case "$st" in
    replace) echo "node_replacement_when_changed = \"$run_tag-$n\"" >>"$work/step.tfvars" ;;
    rotate-ssh-key)
      vms_before=$(node_vm_ids)
      sed -i '/^ssh_public_key_id *=/d' "$work/step.tfvars"
      echo "ssh_public_key_id = \"$LP_ROTATE_SSH_KEY_ID\"" >>"$work/step.tfvars" ;;
    *)
      for kv in ${st//,zones=/ zones=}; do
        case "$kv" in
          nodes=*) sed -i '/^node_count *=/d' "$work/step.tfvars"; echo "node_count = ${kv#nodes=}" >>"$work/step.tfvars" ;;
          zones=*) z=${kv#zones=}; sed -i '/^availability_zones *=/d' "$work/step.tfvars"
                   echo "availability_zones = [\"${z//,/\", \"}\"]" >>"$work/step.tfvars" ;;
        esac
      done ;;
  esac
  if tf "step-$n" apply -no-color -auto-approve "${vars[@]}"; then
    step "$n" ok
    tf "step-$n-replan" plan -no-color -detailed-exitcode "${vars[@]}"; rc=$?
    [ "$rc" = 0 ] && step replan "ok (no changes)" || { step replan "FAILED after $n"; result=1; }
    check_floats "$n"
    if [ "$st" = rotate-ssh-key ]; then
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

exit  # the EXIT trap destroys, checks for leftovers and reports
