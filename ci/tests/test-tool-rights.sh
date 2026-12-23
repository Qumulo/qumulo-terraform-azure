#!/usr/bin/env bash
# Tests for the checks in ci/lifecycle.sh of the wrapper's own tools: the apply's watch, the boot logs,
# and the provisioner log export.
#
# Each case runs the whole script with fakes of az, git, terraform, setsid and sleep on PATH.
#
# Usage: ci/tests/test-tool-rights.sh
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
  "vm list "*) [ -f "$CASE/no-vms" ] || printf 'lpm3f-1-node-1\tid-1\nlpm3f-1-node-2\tid-2\n' ;;
  "vm boot-diagnostics "*)
    [ -f "$CASE/boot-refused" ] && { echo "(AuthorizationFailed) no https://boot.invalid/log?sv=1&sig=SECRET" >&2; exit 1; }
    echo "https://boot.invalid/log?sig=SECRET" ;;
  "monitor log-analytics workspace list "*) [ -f "$CASE/no-workspace" ] || echo 11111111-2222-3333-4444-555555555555 ;;
  "rest --method post "*)
    echo "$*" >>"$CASE/queries"
    [ "$(wc -l <"$CASE/queries")" -le "$(cat "$CASE/log-refusals" 2>/dev/null || echo 0)" ] && { echo "Forbidden({InsufficientAccessError})" >&2; exit 1; }
    echo '{"tables": [{"rows": [["ROWTEXT"]]}]}' ;;
  # For the network-access check: one node, which the fake curl always reaches.
  "network nic list "*) echo '[{"name":"lpm3f-1-node-1-nic","virtualMachine":{"id":"/x/lpm3f-1-node-1"},"ipConfigurations":[{"primary":true,"privateIPAddress":"10.240.0.5"}]}]' ;;
  "network nsg list "*) echo '[{"name":"lpm3f-1-qumulo-cluster-nsg","securityRules":[{"name":"AllowRestAPI","access":"Allow","sourceAddressPrefixes":["10.240.0.0/24"]}]}]' ;;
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
[ -f "$CASE/no-watch" ] && echo "terraform_data.hook_watch[0] (local-exec): az CLI not found" || cat "$CASE/watch-line" 2>/dev/null || echo "terraform_data.hook_watch[0] (local-exec): node VMs: 1 created"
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
run() { # sets out (stdout, one space between label and status) and rc
  local id=00000000-0000-4000-8000-000000000000
  env -i PATH="$fakebin:$PATH" CASE="$CASE" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 0' \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    bash "$script" --auth msi --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(sed -E 's/ +/ /' "$CASE/out" | grep -E '^(apply-watch|boot-logs|provisioner-log|RESULT) ')
}

watch='apply-watch ok' boot='boot-logs ok (2 node VMs)' export='provisioner-log ok'

new_case all-allowed
run
check stdout "$watch"$'\n'"$boot"$'\n'"$export"$'\nRESULT pass' "$out"; check exit 0 "$rc"
check "nothing private is kept" "" "$(grep -r -l -e SECRET -e ROWTEXT "$CASE/log" "$CASE/out" "$CASE/err")"
check "the query names the workspace" 1 "$(grep -c '/v1/workspaces/11111111-2222-3333-4444-555555555555/query' "$CASE/queries")"
check "both logs are in the manifest" 2 "$(cd "$CASE/log" && grep -E ' (boot-logs|provisioner-log)\.stderr$' MANIFEST.sha256 | sha256sum -c --quiet && grep -c -E ' (boot-logs|provisioner-log)\.stderr$' MANIFEST.sha256)"

new_case provisioner-status-alone-is-enough
echo 'terraform_data.hook_watch[0] (local-exec): provisioner: Forming the cluster' >"$CASE/watch-line"
run
check exit 0 "$rc"

new_case watch-prints-nothing-useful
touch "$CASE/no-watch"
run
check stdout $'apply-watch FAILED (no VM or provisioner line)\n'"$boot"$'\n'"$export"$'\nRESULT fail' "$out"; check exit 1 "$rc"

new_case boot-logs-refused
touch "$CASE/boot-refused"
run
check stdout "$watch"$'\nboot-logs FAILED (see boot-logs.stderr)\n'"$export"$'\nRESULT fail' "$out"; check exit 1 "$rc"
check "the token is withheld" "" "$(grep -r -l SECRET "$CASE/log" "$CASE/out" "$CASE/err")"
check "the reason is logged" 6 "$(grep -c AuthorizationFailed "$CASE/log/boot-logs.stderr")"

new_case no-node-vms-listed
touch "$CASE/no-vms"
run
check stdout "$watch"$'\nboot-logs FAILED (see boot-logs.stderr)\n'"$export"$'\nRESULT fail' "$out"

new_case provisioner-log-refused
echo 999 >"$CASE/log-refusals"
run
check stdout "$watch"$'\n'"$boot"$'\nprovisioner-log FAILED (see provisioner-log.stderr)\nRESULT fail' "$out"; check exit 1 "$rc"
check "it asks for 10 minutes" 600 "$(awk '$1 == 30 { s += $1 } END { print s }' "$CASE/sleeps")"
check "every refusal is logged" 21 "$(grep -c InsufficientAccessError "$CASE/log/provisioner-log.stderr")"

new_case provisioner-log-refused-at-first
echo 4 >"$CASE/log-refusals"
run
check stdout "$watch"$'\n'"$boot"$'\nprovisioner-log ok (after N s, try 5)\nRESULT pass' "$(sed -E 's/after [0-9]+ s/after N s/' <<<"$out")"; check exit 0 "$rc"
check "the earlier refusals are only counted" "4 earlier tries failed, then ok" "$(cat "$CASE/log/provisioner-log.stderr")"

new_case no-workspace-listed
touch "$CASE/no-workspace"
run
check stdout "$watch"$'\n'"$boot"$'\nprovisioner-log FAILED (see provisioner-log.stderr)\nRESULT fail' "$out"

echo "tool rights tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
