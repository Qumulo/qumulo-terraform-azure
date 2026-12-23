#!/usr/bin/env bash
# Tests for the node-tags step of ci/lifecycle.sh.
#
# Each case runs the whole script with fakes of az, curl, ip, git, terraform, setsid, sleep and date on
# PATH, and the one step. The fake `az vm|network nic|disk list -o json` answers from
# <group>.<vm|nic|disk> in the case directory, and the listing of node VM ids from ids. Once node_tags
# is applied, NICs and node VM ids answer from the same name with .after, where that file exists.
#
# Usage: ci/tests/test-node-tags.sh
# Needs only bash, coreutils, grep, sed, awk, pkill and jq. Exit 0 when every check passes, 1 otherwise.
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
  "vm list "*"vmId]"*)
    f=ids; [ -f "$CASE/vars" ] && grep -q '^node_tags' "$CASE/vars" && [ -f "$CASE/ids.after" ] && f=ids.after
    cat "$CASE/$f" ;;
  "vm list "*) cat "$CASE/$4.vm" ;;
  "network nsg list "*) echo '[{"name": "lpm3f-1-nsg", "securityRules": [{"name": "AllowRestAPI", "access": "Allow", "sourceAddressPrefixes": ["10.240.0.0/24"]}]}]' ;;
  "network nic list "*)
    f=$5.nic; [ -f "$CASE/vars" ] && grep -q '^node_tags' "$CASE/vars" && [ -f "$CASE/$f.after" ] && f=$f.after
    cat "$CASE/$f" ;;
  "disk list "*) cat "$CASE/$4.disk" ;;
  "group exists "*) echo true ;;
  "vm boot-diagnostics "*) echo https://boot.invalid/log ;;
  "monitor log-analytics workspace list "*) echo 11111111-2222-3333-4444-555555555555 ;;
  *"lease acquire"*) echo 11111111-1111-1111-1111-111111111111 ;;
esac
EOF
# The network-access check runs before the step: a runner outside the allowed range that can connect.
# shellcheck disable=SC2016  # the fake expands this, not this script
printf '#!/bin/sh\necho "$4 via 10.240.1.1 dev eth0 src 10.240.1.4 uid 1000"\n' >"$fakebin/ip"
printf '#!/bin/sh\nexit 0\n' >"$fakebin/curl"
cat >"$fakebin/git" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" clone "*) mkdir -p "${@: -1}" ;;
  *" for-each-ref "*) echo refs/remotes/origin/main ;;
esac
exit 0
EOF
# shellcheck disable=SC2016  # the fakes expand these, not this script
printf '#!/bin/sh\necho "$1" >>"$CASE/terraform"\n[ "$1" != apply ] || cat "$TMPDIR"/*/ci.tfvars "$TMPDIR"/*/step.tfvars >"$CASE/vars" 2>/dev/null || true\necho "terraform_data.hook_watch[0] (local-exec): node VMs: 1 created"\n' >"$fakebin/terraform"
# shellcheck disable=SC2016  # the fakes expand these, not this script
# Some installs of setsid reset PATH, which would run the real terraform.
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$fakebin/setsid"
cat >"$fakebin/sleep" <<'EOF'
#!/usr/bin/env bash
[ "$1" = 15 ] && exec /bin/sleep 15
echo "$1" >>"$CASE/sleeps"
echo $(( $(cat "$CASE/clock") + $1 )) >"$CASE/clock"
EOF
cat >"$fakebin/date" <<'EOF'
#!/usr/bin/env bash
[ "$*" = +%s ] && exec cat "$CASE/clock"
exec /bin/date "$@"
EOF
chmod +x "$fakebin"/*

pass=0 fail=0 failures=()
check() { # $1 what, $2 want, $3 got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1)); failures+=("$case_name: $1: want [$2], got [$3]")
  fi
}
d=lpm3f-1
vm() { jq -n --arg n "$1" --arg t "$2" '{name: $n, tags: {ci_window: $t}}'; }
nic() { jq -n --arg n "$1" --arg t "$2" '{name: ($n + "-nic"), virtualMachine: {id: ("/x/virtualMachines/" + $n)},
  ipConfigurations: [{primary: true, privateIPAddress: "10.240.0.5"}], tags: {ci_window: $t}}'; }
disk() { jq -n --arg n "$1" --arg t "$2" '{name: ($n + "-osdisk"), managedBy: ("/x/virtualMachines/" + $n), tags: {ci_window: $t}}'; }
put() { jq -s . >"$CASE/$1"; }
new_case() { # a cluster of three nodes and a NeuralSearch VM, tagged as it should be
  local n
  case_name=$1; CASE="$work/$1"; mkdir -p "$CASE/tmp"; echo 1000000 >"$CASE/clock"
  for n in 1 2 3; do printf '%s\tid-%s\n' "$d-node-$n" "$n"; done >"$CASE/ids"
  for n in 1 2 3; do vm "$d-node-$n" "node-$n"; done | put main.vm
  # An unattached NIC, such as a private endpoint's, carries no tag and is not checked.
  { for n in 1 2 3; do nic "$d-node-$n" shared; done; echo '{"name": "pe-nic", "virtualMachine": null, "tags": null}'; } | put main.nic
  for n in 1 2 3; do disk "$d-node-$n" shared; done | put main.disk
  vm "$d-search" shared | put main-search.vm
  nic "$d-search" shared | put main-search.nic
  disk "$d-search" shared | put main-search.disk
}
run() { # sets out (the step's lines and RESULT) and rc
  local id=00000000-0000-4000-8000-000000000000
  env -i PATH="$fakebin:$PATH" CASE="$CASE" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 0\nns_provision = '"${search:-true}" \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    bash "$script" --auth msi --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester --step node-tags >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(grep -E '^(node-tags|RESULT)' "$CASE/out" | sed -E 's/ +/ /')
}
failed() { printf 'node-tags ok\nnode-tags-check FAILED (%s)\nRESULT fail' "$1"; }
passed=$'node-tags ok\nnode-tags-check ok (3 node VMs, one value each)\nRESULT pass'

new_case all-tagged
run
check stdout "$passed" "$out"; check exit 0 "$rc"
check "24 values" 24 "$(grep '^node_tags' "$CASE/vars" | grep -o '"node-[0-9]*"' | sort -u | wc -l)"
check "shared value" 1 "$(grep -c 'ci_window *= "shared"' "$CASE/vars")"
check "at most 14 tags" 8 "$(sed -n '/^tags = {/,/^}/p' "$CASE/vars" | grep -c '= "')"

new_case no-search-vm
rm "$CASE"/main-search.*
search=false run
check stdout "$passed" "$out"; check exit 0 "$rc"

new_case two-nodes-share-a-value
{ vm $d-node-1 node-1; vm $d-node-2 node-2; vm $d-node-3 node-2; } | put main.vm
run
check stdout "$(failed 'node values, see node-tags.txt')" "$out"; check exit 1 "$rc"

new_case node-kept-the-shared-value
{ vm $d-node-1 node-1; vm $d-node-2 node-2; vm $d-node-3 shared; } | put main.vm
run
check stdout "$(failed 'node values, see node-tags.txt')" "$out"

new_case disk-took-a-node-value
{ disk $d-node-1 node-1; disk $d-node-2 shared; disk $d-node-3 shared; } | put main.disk
run
check stdout "$(failed 'shared value, see node-tags.txt')" "$out"

new_case search-vm-untagged
echo "{\"name\": \"$d-search\", \"tags\": null}" | put main-search.vm
run
check stdout "$(failed 'shared value, see node-tags.txt')" "$out"

new_case search-nic-untagged
nic "$d-search" - | put main-search.nic
run
check stdout "$(failed 'shared value, see node-tags.txt')" "$out"

# The provider does not update the tags of this disk yet.
new_case search-disk-untagged
echo "{\"name\": \"$d-search-osdisk\", \"managedBy\": \"/x/virtualMachines/$d-search\", \"tags\": null}" | put main-search.disk
run
check stdout "$passed" "$out"; check exit 0 "$rc"

new_case search-disk-not-readable
echo '[]' >"$CASE/main-search.disk"
run
check stdout "$(failed 'tags could not be read')" "$out"; check exit 1 "$rc"

new_case search-nic-not-readable
echo '[]' >"$CASE/main-search.nic"
run
check stdout "$(failed 'tags could not be read')" "$out"

new_case nics-not-readable
echo '[]' >"$CASE/main.nic.after"
run
check stdout "$(failed 'tags could not be read')" "$out"

new_case search-vm-not-readable
echo '[]' >"$CASE/main-search.vm"
run
check stdout "$(failed 'tags could not be read')" "$out"

new_case disk-listing-fails
rm "$CASE/main.disk"
run
check stdout "$(failed 'tags could not be read')" "$out"

new_case node-replaced
sed 's/id-2/id-9/' "$CASE/ids" >"$CASE/ids.after"
run
check stdout "$(failed 'node VMs changed or could not be listed')" "$out"; check exit 1 "$rc"

new_case one-node
sed -n 1p "$CASE/ids" >"$CASE/one"; mv "$CASE/one" "$CASE/ids"
run
check stdout "$(failed 'needs at least 3 nodes')" "$out"; check exit 1 "$rc"

echo "node-tags tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
