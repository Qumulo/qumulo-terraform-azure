#!/usr/bin/env bash
# Tests for the leftovers check of ci/lifecycle.sh.
#
# Each case runs the whole script with fakes of az, git, terraform, setsid, sleep and date on PATH, and no
# steps. The fake `az resource list` answers listing <n> of a group from <group>.<n> in the case
# directory (tab-separated type and name, as `-o tsv` prints them), or from the newest file
# below it; a group with no file is empty, and a file that says FAIL fails the listing. The fake
# sleep moves the fake clock at once, except for the lock renewer's own 15 s.
#
# Usage: ci/tests/test-leftovers.sh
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
  "resource list "*)
    group=$4
    echo "$*" >>"$CASE/lists"
    n=$(grep -c -F -- "resource list -g $group --" "$CASE/lists")
    while [ "$n" -ge 1 ]; do
      if [ -f "$CASE/$group.$n" ]; then
        if grep -q '^FAIL$' "$CASE/$group.$n"; then echo "listing refused" >&2; exit 1; fi
        cat "$CASE/$group.$n"; exit 0
      fi
      n=$((n - 1))
    done ;;
  "group exists "*) [ -f "$CASE/gone" ] && echo false || echo true ;;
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
# shellcheck disable=SC2016  # the fakes expand these, not this script
printf '#!/bin/sh\necho "$1" >>"$CASE/terraform"\necho "terraform_data.hook_watch[0] (local-exec): node VMs: 1 created"\n' >"$fakebin/terraform"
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
new_case() { case_name=$1; CASE="$work/$1"; mkdir -p "$CASE/tmp"; echo 1000000 >"$CASE/clock"; : >"$CASE/lists"; : >"$CASE/sleeps"; }
row() { printf '%s\t%s\n' "$@"; }
run() { # sets out (the leftovers and RESULT lines) and rc
  local id=00000000-0000-4000-8000-000000000000
  env -i PATH="$fakebin:$PATH" CASE="$CASE" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 0\nns_provision = true' \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    bash "$script" --auth msi --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(grep -E '^(leftovers|RESULT) ' "$CASE/out" | sed -E 's/^leftovers +//')
}
lists() { grep -c -F -- "resource list -g $1 --" "$CASE/lists"; }
logged() { cat "$CASE/log/$1" 2>/dev/null; }

none=$'none in the deployment group\nnone in the search group\nRESULT pass'
disk=$(row Microsoft.Compute/disks data-disk-1)

new_case nothing-left
run
check stdout "$none" "$out"; check exit 0 "$rc"; check waits "" "$(cat "$CASE/sleeps")"
check "fake terraform" "init plan apply plan apply destroy" "$(paste -s -d ' ' "$CASE/terraform")"
check query "[?tags.ci_run=='123-1-m' || name=='lpm3f-1' || starts_with(name, 'lpm3f-1-')].[type, name] -o tsv" \
  "$(head -n 1 "$CASE/lists" | sed 's/.*--query //')"

new_case gone-at-the-third-listing
echo "$disk" >"$CASE/main.1"; : >"$CASE/main.3"
run
check stdout "$none" "$out"; check exit 0 "$rc"; check listings 3 "$(lists main)"
check "no leftovers file" "" "$(logged leftovers.tsv)"

new_case still-there-at-the-last-listing
{ echo "$disk"; row Microsoft.Compute/disks data-disk-2; } >"$CASE/main.1"; echo "$disk" >"$CASE/main.2"
echo "$disk" >"$CASE/main-search.1"
run
check stdout $'FOUND 1 in the deployment group (see leftovers.tsv)\nFOUND 1 in the search group (see leftovers.tsv)\nRESULT pass\nRESULT leak' "$out"
check exit 4 "$rc"
check "listings, one limit for both groups" "7 1" "$(lists main) $(lists main-search)"
check waited 180 "$(awk '{ s += $1 } END { print s }' "$CASE/sleeps")"
check "leftovers file" $'main\tMicrosoft.Compute/disks\tdata-disk-1\nmain-search\tMicrosoft.Compute/disks\tdata-disk-1' "$(logged leftovers.tsv)"

new_case listing-fails
echo FAIL >"$CASE/main.1"
run
check stdout $'UNKNOWN in the deployment group (listing failed)\nnone in the search group\nRESULT pass\nRESULT leak' "$out"
check exit 4 "$rc"; check listings 1 "$(lists main)"

new_case listing-fails-later
echo "$disk" >"$CASE/main.1"; echo FAIL >"$CASE/main.2"
run
check stdout $'UNKNOWN in the deployment group (listing failed)\nnone in the search group\nRESULT pass\nRESULT leak' "$out"
check exit 4 "$rc"
check "leftovers file" $'main\tMicrosoft.Compute/disks\tdata-disk-1' "$(logged leftovers.tsv)"

new_case search-group-goes-away
echo "$disk" >"$CASE/main-search.1"; echo FAIL >"$CASE/main-search.2"; : >"$CASE/gone"
run
check stdout "$none" "$out"; check exit 0 "$rc"

echo "leftovers tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
