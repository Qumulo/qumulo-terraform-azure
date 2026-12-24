#!/usr/bin/env bash
# Tests for deletion-protection in ci/lifecycle.sh, above all for a run that ends while protection is on.
#
# Each case runs the whole script with fakes of az, curl, ip, git, terraform, setsid, sleep and date on
# PATH. The fakes keep a small cloud in the case directory: res holds the resource ids, locks the ids
# that carry the provider's lock, flag the deletion_protection of the state. The fake terraform does as
# provider 1.5.1 does (its source, not a run): an apply sets or removes every lock, a refresh writes
# true to the state when every resource has its lock and keeps the value when it can't read them, and a
# destroy is refused while the state says true.
#
# A case changes the fakes with files in its directory: fail-apply holds the number of an apply that
# fails, interrupt the number of one during which the script gets INT; no-refresh, no-delete,
# keeps-a-lock and forgets-a-lock say what goes wrong. lose-lease names the Terraform command (apply or
# destroy) during which the lease of the apply lock is lost; such a case takes 15 real seconds.
#
# Usage: ci/tests/test-protection.sh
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
lock=/providers/Microsoft.Authorization/locks/qumulo-deletion-protection
of() { grep -i "/resourceGroups/$1/" "$CASE/$2"; }
mine() { of "$1" res | grep -E '/lpm3f-1-|/lpm3f1[a-z0-9]{6}[0-9]+$'; }   # what the queries on name and tag leave
case "$*" in
  "lock list -g "*) of "$4" locks | sed "s|\$|$lock|" ;;
  "lock delete "*) echo "AuthorizationFailed: the locks of the subscription" >&2; exit 1 ;;
  "rest --method delete --url "*)
    echo "$5" >>"$CASE/deleted"
    [ ! -e "$CASE/no-delete" ] || exit 1
    [[ "${5,,}" == *"${lock,,}?api-version=2016-09-01" ]] || exit 1
    id=${5%%/providers/microsoft.authorization/*}
    grep -vixF -- "$id" "$CASE/locks" >"$CASE/locks.new"; mv "$CASE/locks.new" "$CASE/locks" ;;
  "vm list "*"].id"*)
    if [[ "$*" == *"'-search'"* ]]; then mine "$4" | grep -- '-search$'; else mine "$4" | grep -- '-node-'; fi
    exit 0 ;;
  "vm list "*) mine "$4" | grep -- '-node-' | sed 's|.*/||; s|$|\tid|' ;;
  "storage account list "*) mine "$5" | grep /storageAccounts/; exit 0 ;;
  "resource list "*) mine "$4" | sed 's|.*/providers/||; s|/\([^/]*\)$|\t\1|' ;;
  "group exists "*) echo true ;;
  "network nic list "*) echo '[{"name":"lpm3f-1-f7d1nr-node-1-nic","virtualMachine":{"id":"/x/lpm3f-1-f7d1nr-node-1"},"ipConfigurations":[{"primary":true,"privateIPAddress":"10.240.0.5"}]}]' ;;
  "network nsg list "*) echo '[{"name":"lpm3f-1-nsg","securityRules":[{"name":"AllowRestAPI","access":"Allow","sourceAddressPrefixes":["10.240.0.0/24"]}]}]' ;;
  "vm boot-diagnostics "*) echo https://boot.invalid/log ;;
  "monitor log-analytics workspace list "*) echo 11111111-2222-3333-4444-555555555555 ;;
  *"lease renew"*) [ ! -e "$CASE/lease-gone" ] ;;
  *"lease acquire"*) echo 11111111-1111-1111-1111-111111111111 ;;
esac
EOF
# Not through env: the process must be called terraform, or pkill would not find it.
cat >"$fakebin/terraform" <<'EOF'
#!/bin/bash
sub=/subscriptions/00000000-0000-4000-8000-000000000000/resourceGroups
own='/lpm3f-1-|/lpm3f1[a-z0-9]{6}[0-9]+$'
ours() { grep -E "$own" "$CASE/$1"; }
drop() { grep -vE "$own" "$CASE/$1" >"$CASE/$1.new"; mv "$CASE/$1.new" "$CASE/$1"; }
echo "$*" | sed -E 's/ -(no-color|auto-approve|var-file=[^ ]*|out=[^ ]*|backend-config=[^ ]*|input=[^ ]*)//g; s/ [^ ]*create.tfplan//' >>"$CASE/terraform"
if [ "$(cat "$CASE/lose-lease" 2>/dev/null)" = "$1" ] && [ ! -e "$CASE/lease-gone" ]; then
  echo $(( $(cat "$CASE/clock") + 60 )) >"$CASE/clock"
  : >"$CASE/lease-gone"
  for _ in {1..400}; do compgen -G "$TMPDIR/*/lock.lost" >/dev/null && break; /bin/sleep 0.1; done
  /bin/sleep 1   # pkill comes right after that file
  [ ! -e "$CASE/killed" ] || exit 130
fi
case "$1" in
  state)
    if [ "$2" = pull ]; then
      jq -n --argjson f "$(cat "$CASE/flag")" '{serial: 7, resources: [
        {type: "qumulo_filesystem_azure", instances: [{attributes: {deletion_protection: $f, name: "c"}}]},
        {type: "terraform_data", instances: [{attributes: {id: "x"}}]}]}'
    else
      cp "$3" "$CASE/pushed"; jq '.resources[0].instances[0].attributes.deletion_protection' "$3" >"$CASE/flag"
    fi ;;
  apply)
    n=$(grep -c '^apply' "$CASE/terraform")
    cat "$TMPDIR"/*/ci.tfvars "$TMPDIR"/*/step.tfvars >"$CASE/vars.$n"
    on=$(sed -n 's/^deletion_protection *= *//p' "$CASE/vars.$n" | tail -n 1)
    # A new SSH key replaces the search VM, which the provider refuses while its state says it is protected.
    key=$(sed -n 's/^ssh_public_key_id *= *//p' "$CASE/vars.$n" | tail -n 1)
    if [ "$n" != 1 ] && [ "$key" != "$(cat "$CASE/key")" ] && [ "$(cat "$CASE/flag")" = true ]; then
      echo "Error: NeuralSearch appliance is protected from deletion" >&2; exit 1
    fi
    echo "$key" >"$CASE/key"
    gen=$n; [ ! -e "$CASE/keeps-its-nodes" ] || gen=1
    drop res
    {
      for i in 1 2 3; do echo "$sub/main/providers/Microsoft.Compute/virtualMachines/lpm3f-1-f7d1nr-node-$gen$i"; done
      for i in 1 2 3 4 5; do echo "$sub/main/providers/Microsoft.Storage/storageAccounts/lpm3f1f7d1nr$i"; done
      # A create that fails has the cluster and no NeuralSearch VM.
      [ "$n" = 1 ] && [ -e "$CASE/fail-apply" ] && [ "$(cat "$CASE/fail-apply")" = 1 ] \
        || echo "$sub/main-search/providers/Microsoft.Compute/virtualMachines/lpm3f-1-f7d1nr-search"
    } >>"$CASE/res"
    old=$(ours locks | tail -n 1)
    drop locks
    if [ "$on" = true ]; then ours res >>"$CASE/locks"; elif [ -e "$CASE/keeps-a-lock" ]; then echo "$old" >>"$CASE/locks"; fi
    [ ! -e "$CASE/forgets-a-lock" ] || sed -i '/node-.2$/d' "$CASE/locks"
    echo "$on" >"$CASE/flag"
    [ "$(cat "$CASE/interrupt" 2>/dev/null)" != "$n" ] || { kill -INT "$PPID"; exit 1; }
    [ "$(cat "$CASE/fail-apply" 2>/dev/null)" != "$n" ] || exit 1
    echo "terraform_data.hook_watch[0] (local-exec): node VMs: 1 created" ;;
  destroy)
    if [[ "$*" != *-refresh=false* && ! -e "$CASE/no-refresh" ]]; then
      if [ -n "$(ours res)" ] && [ "$(ours res | sort)" = "$(ours locks | sort)" ]; then echo true; else echo false; fi >"$CASE/flag"
    fi
    if [ "$(cat "$CASE/flag")" = true ]; then echo "Error: Cluster is protected from deletion" >&2; exit 1; fi
    drop res; drop locks ;;
esac
EOF
# shellcheck disable=SC2016  # the fakes expand these, not this script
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
# Some installs of setsid reset PATH, which would run the real terraform.
# shellcheck disable=SC2016  # the fake expands this, not this script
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
# A shell can't catch an INT that its parent ignores, which Terraform can. So this one only finds the
# process, and the fake terraform ends itself.
cat >"$fakebin/pkill" <<'EOF'
#!/usr/bin/env bash
[ "$1" = -INT ] && pgrep "${@:2}" >>"$CASE/killed" || { rm -f "$CASE/killed"; exit 1; }
EOF
chmod +x "$fakebin"/*

pass=0 fail=0 failures=()
check() { # $1 what, $2 want, $3 got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1)); failures+=("$case_name: $1: want [$2], got [$3]")
  fi
}
sub=/subscriptions/00000000-0000-4000-8000-000000000000/resourceGroups
# Another run's VM and storage account, whose names begin like this run's. They must keep their locks.
others=$(printf '%s\n' "$sub/main/providers/Microsoft.Compute/virtualMachines/lpm3f-12-q7w2ek-node-1" \
  "$sub/main/providers/Microsoft.Storage/storageAccounts/lpm3f12q7w2ek1")
new_case() {
  case_name=$1; CASE="$work/$1"; mkdir -p "$CASE/tmp"; echo 1000000 >"$CASE/clock"
  : >"$CASE/sleeps"; : >"$CASE/deleted"; echo false >"$CASE/flag"
  echo "$others" >"$CASE/res"; echo "$others" >"$CASE/locks"
}
run() { # $@ the steps, default deletion-protection; sets out (the lines about protection, the destroy and after) and rc
  local id=00000000-0000-4000-8000-000000000000 st args=()
  [ $# -gt 0 ] || set -- deletion-protection
  for st in "$@"; do [ -z "$st" ] || args+=(--step "$st"); done
  env -i PATH="$fakebin:$PATH" CASE="$CASE" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 0\ndeletion_protection = '"${inputs:-false}"$'\nns_provision = true' \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    LP_ROTATE_SSH_KEY_ID="/subscriptions/$id/resourceGroups/keys/providers/Microsoft.Compute/sshPublicKeys/second" \
    bash "$script" --auth msi --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester "${args[@]}" >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(grep -E '^(protection|destroy|leftovers|RESULT)' "$CASE/out" | sed -E 's/ +/ /')
}
clean() { # what every case must end with, however it went: nothing left, and the other run untouched
  check "this run's resources and locks are gone" "$others"$'\n'"$others" "$(cat "$CASE/res" "$CASE/locks")"
  check "no other lock was deleted" 0 "$(grep -c -E 'lpm3f-12|lpm3f12' "$CASE/deleted")"
}
commands() { paste -s -d '|' "$CASE/terraform"; }
locked='protection ok (3 node VMs, 5 storage accounts, 1 NeuralSearch VMs locked after'
dropped='protection-off ok (no locks left before the destroy)'
verdict() { grep -v '^leftovers none' <<<"$out"; }

new_case on-and-off
run
check stdout "$locked create)"$'\nprotection-off ok\nprotection ok (no locks left)\ndestroy ok\nRESULT pass' "$(verdict)"
check commands 'init|plan|apply|plan -detailed-exitcode|apply|apply|destroy' "$(commands)"
check "on at the create, over the inputs" 'deletion_protection = false|deletion_protection = true' "$(grep ^deletion_ "$CASE/vars.1" | paste -s -d '|')"
check "still on at the tag edit" 'deletion_protection = true' "$(grep ^deletion_ "$CASE/vars.2" | tail -n 1)"
check "off at last, once in the file" 'deletion_protection = false|deletion_protection = false' "$(grep ^deletion_ "$CASE/vars.3" | paste -s -d '|')"
check "the script deleted no lock itself" "" "$(cat "$CASE/deleted")"
clean

new_case not-asked-for
run ''
check stdout $'destroy ok\nRESULT pass' "$(verdict)"
check commands 'init|plan|apply|plan -detailed-exitcode|apply|destroy' "$(commands)"
check "the inputs decide" 'deletion_protection = false' "$(grep ^deletion_ "$CASE/vars.1")"
clean

new_case after-every-step
run deletion-protection zones=2 replace
check stdout "$locked create)"$'\n'"$locked zones-2)"$'\n'"$locked replace)"$'\nprotection-off ok\nprotection ok (no locks left)\ndestroy ok\nRESULT pass' "$(verdict)"
clean

new_case off-while-the-ssh-key-changes
: >"$CASE/keeps-its-nodes"
run deletion-protection rotate-ssh-key zones=2
check stdout "$locked create)"$'\nprotection-off ok\nprotection ok (no locks left)\n'"$locked rotate-ssh-key)"$'\n'"$locked zones-2)"$'\nprotection-off ok\nprotection ok (no locks left)\ndestroy ok\nRESULT pass' "$(verdict)"
check "off, the new key, on again" 'false|false|true|true|false' "$(for n in 3 4 5 6 7; do sed -n 's/^deletion_protection *= *//p' "$CASE/vars.$n" | tail -n 1; done | paste -s -d '|')"
clean

new_case the-ssh-key-change-fails
echo 4 >"$CASE/fail-apply"
run deletion-protection rotate-ssh-key
check stdout "$locked create)"$'\nprotection-off ok\nprotection ok (no locks left)\ndestroy ok\nRESULT fail' "$(verdict)"
check "protection is not turned on again" 4 "$(grep -c ^apply "$CASE/terraform")"
clean

new_case protection-cannot-be-turned-on-again
echo 5 >"$CASE/fail-apply"
run deletion-protection rotate-ssh-key
check stdout "$locked create)"$'\nprotection-off ok\nprotection ok (no locks left)\nprotection FAILED (could not be turned on again after rotate-ssh-key)\n'"$dropped"$'\ndestroy ok\nRESULT fail' "$(verdict)"
clean

new_case interrupted-while-protection-is-turned-on-again
echo 5 >"$CASE/interrupt"
run deletion-protection rotate-ssh-key
check result "$dropped"$'\ndestroy ok\nRESULT not-tested' "$(verdict | tail -n 3)"
clean

new_case together-with-start-nodes
run start-nodes=3 deletion-protection
check "both are set at the create" 'node_count = 3|deletion_protection = true' "$(grep -E '^(node_count|deletion_)' "$CASE/vars.1" | tail -n 2 | paste -s -d '|')"
clean

new_case half-made-cluster
echo 1 >"$CASE/fail-apply"
run
check stdout "$dropped"$'\ndestroy ok\nRESULT fail' "$(verdict)"
check "no second apply" 'init|plan|apply|destroy' "$(commands)"
check "every lock" 8 "$(wc -l <"$CASE/deleted")"
clean

new_case a-step-fails
echo 3 >"$CASE/fail-apply"
run deletion-protection zones=2
check stdout "$locked create)"$'\n'"$dropped"$'\ndestroy ok\nRESULT fail' "$(verdict)"
check "no further apply" 'init|plan|apply|plan -detailed-exitcode|apply|apply|destroy' "$(commands)"
clean

for n in 1 2 3 4; do   # the create, the tag edit, a step, and the apply that turns protection off
  new_case "interrupted-in-apply-$n"
  echo "$n" >"$CASE/interrupt"
  run deletion-protection zones=2
  check result "$dropped"$'\ndestroy ok\nRESULT not-tested' "$(verdict | tail -n 3)"; check exit 3 "$rc"
  check applies "$n" "$(grep -c ^apply "$CASE/terraform")"
  clean
done

new_case locks-not-readable-by-the-provider
echo 1 >"$CASE/fail-apply"; : >"$CASE/no-refresh"
run
check stdout "$dropped"$'\ndestroy ok (retried without refresh)\nRESULT fail' "$(verdict)"
check commands 'init|plan|apply|destroy|state pull|state push' "$(commands | sed -E 's/(push) .*/\1/')"
check "the state that was written" '8 [false,null]' "$(jq -r '"\(.serial) \([.resources[].instances[].attributes.deletion_protection] | tojson)"' "$CASE/pushed")"
check "the retry" 'destroy -refresh=false' "$(tail -n 1 "$CASE/terraform")"
check "the state is in no log" "" "$(grep -l '"serial"' -r "$CASE/log")"
clean

new_case locks-cannot-be-deleted
echo 1 >"$CASE/fail-apply"; : >"$CASE/no-delete"
run
check stdout $'protection-off not complete (see locks.stderr)\ndestroy ok (retried without refresh)\nRESULT fail' "$(verdict)"
check "the time it tried" 180 "$(awk '$1 == 10 { s += $1 } END { print s }' "$CASE/sleeps")"
clean

new_case the-off-apply-fails
echo 3 >"$CASE/fail-apply"
run
check stdout "$locked create)"$'\nprotection-off FAILED\n'"$dropped"$'\ndestroy ok\nRESULT fail' "$(verdict)"
clean

new_case a-lock-stays-after-the-off-apply
: >"$CASE/keeps-a-lock"
run
check stdout "$locked create)"$'\nprotection-off ok\nprotection FAILED (locks left or not readable, see locks.txt)\n'"$dropped"$'\ndestroy ok\nRESULT fail' "$(verdict)"
check "one lock was left" 1 "$(sort -u "$CASE/deleted" | wc -l)"
clean

new_case a-node-without-its-lock
: >"$CASE/forgets-a-lock"
run
check stdout $'protection FAILED after create (see locks.txt)\n'"$dropped"$'\ndestroy ok\nRESULT fail' "$(verdict)"
check "waited for the lists" 120 "$(awk '$1 == 20 { s += $1 } END { print s }' "$CASE/sleeps")"
clean

# On from the inputs alone: no step turns it off, and the destroy must still work.
new_case on-in-the-inputs-only
inputs=true run ''
check stdout $'destroy ok (retried without refresh)\nRESULT pass' "$(verdict)"
clean

new_case the-apply-locks-lease-is-lost-in-an-apply
echo apply >"$CASE/lose-lease"
run
check stdout "$dropped"$'\ndestroy ok\nRESULT not-tested' "$(verdict)"
check "the apply was stopped" 'init|plan|apply|destroy' "$(commands)"
check "it says why" 1 "$(grep -c '^lock  *LOST' "$CASE/out")"
clean

new_case the-apply-locks-lease-is-lost-in-the-destroy
echo destroy >"$CASE/lose-lease"
run
check stdout "$locked create)"$'\nprotection-off ok\nprotection ok (no locks left)\ndestroy ok\nRESULT pass' "$(verdict)"
check "the lease was lost" 1 "$(grep -c ' lost$' "$CASE/log/lock.log")"
check "the destroy was not stopped" 'destroy' "$(commands | sed 's/.*|//')"
clean

for steps in 'zones=2 deletion-protection' 'deletion-protection deletion-protection' 'deletion-protection start-nodes=3' 'deletion-protection=1'; do
  rm -rf "$work/arguments"; new_case arguments
  read -ra list <<<"$steps"
  run "${list[@]}"
  check "$steps" "3 " "$rc $(cat "$CASE/out")"
done

echo "protection tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
