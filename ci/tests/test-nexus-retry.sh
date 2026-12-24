#!/usr/bin/env bash
# Tests for the second try of a plan or a create in ci/lifecycle.sh, when Nexus did not answer.
#
# Each case runs the whole script with fakes of az, git, terraform, setsid, sleep and date on PATH.
# The fake terraform numbers its plans. Plan <n> prints the text of the case's file plan.<n>, if there
# is one, to stderr and ends with the status in that file's first line. Applies do the same with
# apply.<n>; any other command passes.
#
# Usage: ci/tests/test-nexus-retry.sh
# Needs only bash, coreutils, grep, sed, awk, pkill, curl and jq. Exit 0 when every check passes, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script="$here/../lifecycle.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fakebin="$work/bin"
mkdir -p "$fakebin"

cat >"$fakebin/az" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  # For the network-access check: one node, which the fake curl always reaches.
  "network nic list "*) echo '[{"name":"lpm3f-1-node-1-nic","virtualMachine":{"id":"/x/lpm3f-1-node-1"},"ipConfigurations":[{"primary":true,"privateIPAddress":"10.240.0.5"}]}]' ;;
  "network nsg list "*) echo '[{"name":"lpm3f-1-qumulo-cluster-nsg","securityRules":[{"name":"AllowRestAPI","access":"Allow","sourceAddressPrefixes":["10.240.0.0/24"]}]}]' ;;
  "vm list "*) printf 'lpm3f-1-node-1\tid-1\n' ;;
  "vm boot-diagnostics "*) echo https://boot.invalid/log ;;
  "monitor log-analytics workspace list "*) echo 11111111-2222-3333-4444-555555555555 ;;
  *"lease acquire"*) echo 11111111-1111-1111-1111-111111111111 ;;
esac
exit 0
EOF
# shellcheck disable=SC2016  # the fake expands this, not this script
printf '#!/bin/sh\necho "$4 dev eth0 src 10.240.1.4 uid 1000"\n' >"$fakebin/ip"
printf '#!/bin/sh\nexit 0\n' >"$fakebin/curl"
cat >"$fakebin/git" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" clone "*) mkdir -p "${@: -1}" ;;
  *" for-each-ref "*) echo refs/remotes/origin/main ;;
esac
exit 0
EOF
cat >"$fakebin/terraform" <<'EOF'
#!/usr/bin/env bash
echo "$1" >>"$CASE/terraform"
echo "terraform_data.hook_watch[0] (local-exec): node VMs: 1 created"
[ "$1" = apply ] && echo "$*" >>"$CASE/applies"
[[ "$1" =~ ^(plan|apply)$ ]] || exit 0
file="$CASE/$1.$(grep -c -x "$1" "$CASE/terraform")"
[ -f "$file" ] || exit 0
echo "provider log" >"$TF_LOG_PATH"
tail -n +2 "$file" >&2
exit "$(head -n 1 "$file")"
EOF
# Some installs of setsid reset PATH, which would run the real terraform.
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$fakebin/setsid"
cat >"$fakebin/sleep" <<'EOF'
#!/usr/bin/env bash
[ "$1" = 15 ] && exec /bin/sleep 15
echo "$1" >>"$CASE/sleeps"
EOF
chmod +x "$fakebin"/*

pass=0 fail=0 failures=()
check() { # $1 what, $2 want, $3 got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1)); failures+=("$case_name: $1: want [$2], got [$3]")
  fi
}
new_case() { case_name=$1; CASE="$work/$1"; mkdir -p "$CASE/tmp"; : >"$CASE/sleeps"; }
plan() { printf '%s\n' "$2" "${@:3}" >"$CASE/plan.$1"; } # $1 which plan, $2 its status, rest: stderr
apply() { printf '%s\n' "$2" "${@:3}" >"$CASE/apply.$1"; } # the same for an apply
run() { # $@ extra arguments; sets out (stdout, one space between label and status) and rc
  local id=00000000-0000-4000-8000-000000000000
  env -i PATH="$fakebin:$PATH" CASE="$CASE" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 0' \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    bash "$script" --auth msi --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester "$@" >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(sed -E 's/ +/ /' "$CASE/out" | grep -E '^(plan|apply FAILED|replan|zones-1|RESULT)( |$)')
}
calls() { paste -s -d ' ' "$CASE/terraform"; }
retries() { find "$CASE/log" -name 'nexus-retry-*' -printf '%f\n' | sort | paste -s -d ' '; }
nexus='Error: Could not contact Nexus'
good=$'plan ok\nreplan ok (no changes)\nRESULT pass'

new_case nexus-answers
run
check stdout "$good" "$out"; check exit 0 "$rc"; check calls "init plan apply plan apply destroy" "$(calls)"
check retries "" "$(retries)"; check waits "" "$(cat "$CASE/sleeps")"

new_case first-plan-retried
plan 1 1 '' "$nexus"
run
check stdout "$good" "$out"; check exit 0 "$rc"; check calls "init plan plan apply plan apply destroy" "$(calls)"
check retries "nexus-retry-plan.stderr nexus-retry-plan.stdout nexus-retry-plan.tf.log" "$(retries)"
check waits 30 "$(cat "$CASE/sleeps")"
check "first try kept" "$nexus" "$(grep Nexus "$CASE/log/plan.stderr")"
check "logs in the manifest" 3 "$(grep -c ' nexus-retry-' "$CASE/log/MANIFEST.sha256")"
check "the scan takes the logs" "tripwire: clean" \
  "$(bash "$here/../tripwire/scan.sh" -m "$CASE/log/MANIFEST.sha256" -o "$CASE/hits" 2>&1 | grep -o '^tripwire: clean')"

new_case replan-retried
plan 2 1 "$nexus"
run
check stdout "$good" "$out"; check exit 0 "$rc"

new_case step-replan-retried
plan 3 1 "$nexus"
run --step zones=1
check stdout $'plan ok\nreplan ok (no changes)\nzones-1 ok\nreplan ok (no changes)\nRESULT pass' "$out"
check exit 0 "$rc"
check retries "nexus-retry-step1-zones-1-replan.stderr nexus-retry-step1-zones-1-replan.stdout nexus-retry-step1-zones-1-replan.tf.log" "$(retries)"

new_case only-one-retry
plan 1 1 "$nexus"; plan 2 1 "$nexus"
run
check stdout $'plan FAILED\nRESULT fail' "$out"; check exit 1 "$rc"; check calls "init plan plan" "$(calls)"

new_case second-try-finds-changes
plan 2 1 "$nexus"; plan 3 2
run
check stdout $'plan ok\nreplan FAILED (changes after a fresh apply)\nRESULT fail' "$out"; check exit 1 "$rc"

new_case second-try-finds-the-state-locked
plan 1 1 "$nexus"; plan 2 1 'Error: Error acquiring the state lock'
run
check stdout $'plan FAILED (state locked)\nRESULT not-tested' "$out"; check exit 3 "$rc"

new_case state-locked-at-once
plan 1 1 'Error: Error acquiring the state lock'
run
check stdout $'plan FAILED (state locked)\nRESULT not-tested' "$out"; check exit 3 "$rc"; check calls "init plan" "$(calls)"

new_case another-error
plan 1 1 'Error: Invalid value for variable'
run
check stdout $'plan FAILED\nRESULT fail' "$out"; check exit 1 "$rc"; check calls "init plan" "$(calls)"

new_case changes-are-not-retried
plan 2 2 "$nexus"
run
check stdout $'plan ok\nreplan FAILED (changes after a fresh apply)\nRESULT fail' "$out"; check retries "" "$(retries)"

# What the provider prints when the registration of a new cluster fails; $1 is the HTTP status.
register() { printf '%s\n' '' 'Error: Could not register cluster with Nexus' '' \
  '  with qumulo_filesystem_azure.cluster,' '  on main.tf line 137, in resource "qumulo_filesystem_azure" "cluster":' '' \
  'The provider could not get a Nexus registration key for the cluster: register' \
  'cluster 00000000-0000-4000-8000-000000000000 in Nexus account 1: nexus API' "error (HTTP $1): <html>" '</html>' ''; }
unchanged=$'Nothing was changed. Re-run `terraform apply` once the underlying issue is\nresolved.'

new_case create-retried
apply 1 1 "$(register 502)" "$unchanged"
run
check stdout "$good" "$out"; check exit 0 "$rc"; check calls "init plan apply apply plan apply destroy" "$(calls)"
check retries "nexus-retry-apply.stderr nexus-retry-apply.stdout nexus-retry-apply.tf.log" "$(retries)"
check waits 60 "$(cat "$CASE/sleeps")"
check "first try used the saved plan" 1 "$(sed -n 1p "$CASE/applies" | grep -c 'create.tfplan$')"
check "second try used the inputs" 1 "$(sed -n 2p "$CASE/applies" | grep -c -e '-var-file=.*ci.tfvars -var-file=.*step.tfvars$')"
check "logs in the manifest" 3 "$(grep -c ' nexus-retry-apply' "$CASE/log/MANIFEST.sha256")"

new_case create-retried-once
apply 1 1 "$(register 503)" "$unchanged"; apply 2 1 "$(register 503)" "$unchanged"
run
check stdout $'plan ok\napply FAILED\nRESULT fail' "$out"; check exit 1 "$rc"; check calls "init plan apply apply destroy" "$(calls)"

for create in "refused $(register 403)|$unchanged" "changed $(register 502)|The cluster was created." \
  "two-errors $(register 502)|$unchanged"$'\n\nError: Another one' "other-error Error: Quota exceeded (HTTP 500)|$unchanged"; do
  new_case "create-not-retried-${create%% *}"
  create=${create#* }
  apply 1 1 "${create%|*}" "${create##*|}"
  run
  check stdout $'plan ok\napply FAILED\nRESULT fail' "$out"; check exit 1 "$rc"; check calls "init plan apply destroy" "$(calls)"; check retries "" "$(retries)"
done

echo "nexus retry tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
