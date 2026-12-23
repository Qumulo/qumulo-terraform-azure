#!/usr/bin/env bash
# Tests for the network-access check of ci/lifecycle.sh.
#
# Each case runs the whole script with fakes of az, curl, ip, git, terraform, setsid, sleep and date on
# PATH. The fake az answers from the nics and nsgs files in the case directory (a file that says FAIL
# fails the command), the fake ip gives the runner's address from self, and the fake curl exits with
# the code on the line of curl-codes that matches its try, or 0.
#
# Usage: ci/tests/test-network-access.sh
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
answer() { ! grep -q '^FAIL$' "$CASE/$1" || exit 1; cat "$CASE/$1"; }
case "$*" in
  "network nic list "*) answer nics ;;
  "network nsg list "*) answer nsgs ;;
  "group exists "*) echo true ;;
  "vm list "*) printf 'lpm3f-1-node-1\tid-1\n' ;;
  "vm boot-diagnostics "*) echo https://boot.invalid/log ;;
  "monitor log-analytics workspace list "*) echo 11111111-2222-3333-4444-555555555555 ;;
  *"lease acquire"*) echo 11111111-1111-1111-1111-111111111111 ;;
esac
exit 0
EOF
cat >"$fakebin/ip" <<'EOF'
#!/usr/bin/env bash
[ -s "$CASE/self" ] || exit 2
echo "$4 via 10.240.1.1 dev eth0 src $(cat "$CASE/self") uid 1000"
EOF
cat >"$fakebin/curl" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *:8000/* ]] || exit 0
echo "$*" >>"$CASE/curls"
code=$(sed -n "$(grep -c . "$CASE/curls")p" "$CASE/curl-codes")
exit "${code:-0}"
EOF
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
new_case() { # a node at 10.240.0.5, a runner in another subnet, and allow_cidrs at the cluster's subnet
  case_name=$1; CASE="$work/$1"; mkdir -p "$CASE/tmp"; echo 1000000 >"$CASE/clock"; : >"$CASE/sleeps"; : >"$CASE/curls"; : >"$CASE/curl-codes"
  echo 10.240.1.4 >"$CASE/self"
  jq -n '[{name: "lpm3f-1-node-1-nic", tags: {ci_run: "123-1-m"}, virtualMachine: {id: "/x/lpm3f-1-node-1"},
    ipConfigurations: [{primary: true, privateIPAddress: "10.240.0.5"}, {primary: false, privateIPAddress: "10.240.0.9"}]}]' >"$CASE/nics"
  allow 10.240.0.0/24
}
allow() { # the ranges of the node API rule
  jq -n '[{name: "lpm3f-1-qumulo-cluster-nsg", securityRules: [{name: "AllowRestAPI", access: "Allow",
    sourceAddressPrefix: null, sourceAddressPrefixes: $ARGS.positional}]}]' --args "$@" >"$CASE/nsgs"
}
run() { # sets out (the check and RESULT) and rc
  local id=00000000-0000-4000-8000-000000000000
  env -i PATH="$fakebin:$PATH" CASE="$CASE" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 0' \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    bash "$script" --auth msi --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(grep -E '^(network-access|RESULT)' "$CASE/out" | sed -E 's/ +/ /')
}
passed=$'network-access ok (reachable from outside allow_cidrs, as documented)\nRESULT pass'
bad() { printf 'network-access FAILED (%s)\nRESULT fail' "$1"; }

new_case reachable
run
check stdout "$passed" "$out"; check exit 0 "$rc"; check tries 1 "$(grep -c . "$CASE/curls")"
check "the node's own address" 1 "$(grep -c 'https://10.240.0.5:8000/' "$CASE/curls")"
check "no addresses printed" "" "$(grep -F 10.240. "$CASE/out")"

new_case reachable-at-the-third-try
printf '28\n7\n' >"$CASE/curl-codes"
run
check stdout "$passed" "$out"; check tries 3 "$(grep -c . "$CASE/curls")"

new_case never-reachable
printf '28\n28\n28\n' >"$CASE/curl-codes"
run
check stdout "$(bad 'no connection')" "$out"; check exit 1 "$rc"; check tries 3 "$(grep -c . "$CASE/curls")"

# A runner that allow_cidrs admits proves nothing.
n=0
for ranges in "10.240.1.0/28" "10.0.0.0/8" "192.168.0.0/16 10.240.0.0/22" "10.240.1.4" "10.240.1.4/32" "0.0.0.0/0" "VirtualNetwork" "*"; do
  n=$((n + 1)); new_case "runner-inside-$n"
  set -f; # shellcheck disable=SC2086  # one argument per range
  allow $ranges; set +f
  run
  check "stdout for $ranges" "$(bad 'the runner is inside allow_cidrs')" "$out"; check tries 0 "$(grep -c . "$CASE/curls")"
done
new_case runner-just-outside
allow 10.240.1.8/29 10.240.1.5/32 10.240.0.0/24
run
check stdout "$passed" "$out"

for f in nics nsgs; do
  new_case "$f-refused"; echo FAIL >"$CASE/$f"
  run
  check stdout "$(bad 'could not be read')" "$out"
  new_case "$f-empty"; echo '[]' >"$CASE/$f"
  run
  check stdout "$(bad 'could not be read')" "$out"
done
new_case no-route
: >"$CASE/self"
run
check stdout "$(bad 'could not be read')" "$out"

echo "network access tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
