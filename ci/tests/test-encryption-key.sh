#!/usr/bin/env bash
# Tests for the encryption-key and key-grants checks of ci/lifecycle.sh.
#
# Each case runs the whole script with fakes of az, curl, ip, git, terraform, setsid, sleep and date on
# PATH. The fake az answers from files in the case directory: ids, sets, disks, accounts, identities, and
# grants.<n> for the <n>th read of the role assignments, or the newest file below it. A file that says
# FAIL fails the command.
#
# Usage: ci/tests/test-encryption-key.sh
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
  "vm list "*) answer ids ;;
  "disk-encryption-set list "*"[?starts_with(name, 'lpm3f-1-') && ends_with(name, '-disk-encryption-set')].identity.principalId"*) answer set-principal ;;
  "disk-encryption-set list "*"-o json") answer sets ;;
  "disk list "*) answer disks ;;
  "storage account list "*) answer accounts ;;
  "identity list "*"[?starts_with(name, 'lpm3f-1-') && ends_with(name, '-storage-cmk')].principalId"*) answer identities ;;
  "rest "*roleAssignments*)
    echo "$*" >>"$CASE/reads"
    n=$(grep -c . "$CASE/reads")
    while [ "$n" -ge 1 ]; do [ -f "$CASE/grants.$n" ] && { answer "grants.$n"; exit; }; n=$((n - 1)); done ;;
  "group exists "*) echo true ;;
  # For the checks before the destroy that these cases do not test.
  "network nsg list "*) echo '[{"name": "lpm3f-1-nsg", "securityRules": [{"name": "AllowRestAPI", "access": "Allow", "sourceAddressPrefixes": ["10.240.0.0/24"]}]}]' ;;
  "network nic list "*) echo '[{"name": "lpm3f-1-node-1-nic", "virtualMachine": {"id": "/x/virtualMachines/lpm3f-1-node-1"}, "ipConfigurations": [{"primary": true, "privateIPAddress": "10.240.0.5"}]}]' ;;
  "vm boot-diagnostics "*) echo https://boot.invalid/log ;;
  "monitor log-analytics workspace list "*) echo 11111111-2222-3333-4444-555555555555 ;;
  "rest "*api.loganalytics.io*) echo RawData ;;
  *"lease acquire"*) echo 11111111-1111-1111-1111-111111111111 ;;
esac
exit 0
EOF
# A runner outside the allowed range that can connect.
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
printf '#!/bin/sh\necho "$1" >>"$CASE/terraform"\necho "terraform_data.hook_watch[0] (local-exec): node VMs: 1 created"\n[ "$1" != apply ] || [ ! -f "$CASE/apply-fails" ] || exit 1\n[ ! -f "$CASE/stop-at-apply-2" ] || [ "$(grep -c "^apply" "$CASE/terraform")" != 2 ] || [ "$1" != apply ] || kill -TERM "$PPID"\n' >"$fakebin/terraform"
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
sub=/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups
key="$sub/keys-rg/providers/Microsoft.KeyVault/vaults/My-Vault/keys/my-key"
set_id="$sub/main/providers/Microsoft.Compute/diskEncryptionSets/$d-abc123-disk-encryption-set"
sets() { jq -n --arg id "$set_id" --arg url "$1" '[{id: $id, activeKey: {keyUrl: $url}}]' >"$CASE/sets"; }
disk() { jq -n --arg vm "$1" --arg n "$2" --arg s "$3" '{name: $n, managedBy: ("/x/virtualMachines/" + $vm), encryption: {diskEncryptionSetId: (if $s == "" then null else $s end)}}'; }
account() { # $1 name, $2 key source, $3 key name, $4 run
  jq -n --arg n "$1" --arg s "$2" --arg k "$3" --arg t "${4:-123-1-m}" '{name: $n, tags: {ci_run: $t}, encryption: {keySource: $s,
    keyVaultProperties: (if $s == "Microsoft.Storage" then null else {keyVaultUri: "https://my-vault.vault.azure.net/", keyName: $k} end)}}'
}
good_disks() { for n in 1 2 3; do disk "$d-node-$n" "os-$n" "$set_id"; disk "$d-node-$n" "data-$n" "${set_id^^}"; done; }
new_case() { # a cluster of three nodes that uses the key everywhere
  local n
  case_name=$1; CASE="$work/$1"; mkdir -p "$CASE/tmp"; echo 1000000 >"$CASE/clock"; : >"$CASE/sleeps"; : >"$CASE/reads"
  for n in 1 2 3; do printf '%s\tid-%s\n' "$d-node-$n" "$n"; done >"$CASE/ids"
  sets https://my-vault.vault.azure.net/keys/my-key/0123456789abcdef
  good_disks | jq -s . >"$CASE/disks"
  { account sta Microsoft.Keyvault my-key; account stb Microsoft.Keyvault my-key; } | jq -s . >"$CASE/accounts"
  echo principal-1 >"$CASE/set-principal"; echo principal-2 >"$CASE/identities"
}
run() { # sets out (the two checks and RESULT) and rc
  local id=00000000-0000-4000-8000-000000000000
  env -i PATH="$fakebin:$PATH" CASE="$CASE" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 0\n'"${key:+key_vault_key_id = \"$key\"}" \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    bash "$script" --auth msi --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester "$@" >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(grep -E '^(encryption-key|key-grants|RESULT)' "$CASE/out" | sed -E 's/ +/ /')
}
created='encryption-key ok (6 disks, 2 storage accounts)'
gone='key-grants ok (none left)'
bad() { printf 'encryption-key FAILED (%s)\n%s\nRESULT fail' "$1" "$gone"; }

new_case key-used-everywhere
run
check stdout "$created"$'\n'"$gone"$'\nRESULT pass' "$out"; check exit 0 "$rc"
check "no IDs printed" "" "$(grep -i -E 'my-vault|my-key|principal-|subscriptions' "$CASE/out")"
check "both identities read" 2 "$(grep -c . "$CASE/reads")"
check "read on the vault" 2 "$(grep -c "vaults/My-Vault/providers/Microsoft.Authorization/roleAssignments?" "$CASE/reads")"
check "log hashed" 1 "$(grep -c ' encryption-key.txt$' "$CASE/log/MANIFEST.sha256")"

new_case after-a-step-too
run --step nodes=4
check stdout "$created"$'\n'"$created"$'\n'"$gone"$'\nRESULT pass' "$out"

new_case no-key-no-checks
key='' run
check stdout "RESULT pass" "$out"; check "no reads" "" "$(cat "$CASE/reads")"

new_case disk-without-the-set
{ good_disks; disk "$d-node-2" data-9 ""; } | jq -s . >"$CASE/disks"
run
check stdout "$(bad 'disks, see encryption-key.txt')" "$out"; check exit 1 "$rc"

new_case provisioner-disk-without-the-set
{ good_disks; disk "$d-provisioner" os ""; } | jq -s . >"$CASE/disks"
run
check stdout "$(bad 'disks, see encryption-key.txt')" "$out"

new_case set-with-another-key
sets https://my-vault.vault.azure.net/keys/my-key-2/0123456789abcdef
run
check stdout "$(bad 'disks, see encryption-key.txt')" "$out"

new_case set-with-another-vault
sets https://my-vault-2.vault.azure.net/keys/my-key/0123456789abcdef
run
check stdout "$(bad 'disks, see encryption-key.txt')" "$out"

new_case account-with-microsoft-keys
{ account sta Microsoft.Keyvault my-key; account stb Microsoft.Storage ''; } | jq -s . >"$CASE/accounts"
run
check stdout "$(bad 'storage accounts, see encryption-key.txt')" "$out"

new_case account-with-another-key
{ account sta Microsoft.Keyvault my-key; account stb Microsoft.Keyvault other; } | jq -s . >"$CASE/accounts"
run
check stdout "$(bad 'storage accounts, see encryption-key.txt')" "$out"

# The package storage account of an air-gapped deployment, and another run's account.
new_case accounts-not-checked
{ account sta Microsoft.Keyvault my-key; account stb Microsoft.Keyvault my-key; account lpm3f1abc123stg Microsoft.Storage ''
  account other Microsoft.Storage '' 999-1-m; } | jq -s . >"$CASE/accounts"
run
check stdout "$created"$'\n'"$gone"$'\nRESULT pass' "$out"

for f in disks accounts; do
  new_case "$f-empty"; echo '[]' >"$CASE/$f"
  run
  check stdout "$(bad 'could not be read')" "$out"
done
for f in sets disks accounts; do
  new_case "$f-refused"; echo FAIL >"$CASE/$f"
  run
  check stdout "$(bad 'could not be read')" "$out"
done

new_case grant-listed-for-a-while
echo /x/roleAssignments/1 >"$CASE/grants.1"; : >"$CASE/grants.5"
run
check stdout "$created"$'\n'"$gone"$'\nRESULT pass' "$out"; check exit 0 "$rc"

new_case grant-left
echo /x/roleAssignments/1 >"$CASE/grants.1"
run
check stdout "$created"$'\nkey-grants FAILED (2 left, see key-grants.txt)\nRESULT pass\nRESULT leak' "$out"; check exit 4 "$rc"
check "log hashed" 1 "$(grep -c ' key-grants.txt$' "$CASE/log/MANIFEST.sha256")"

new_case grants-refused
echo FAIL >"$CASE/grants.1"
run
check stdout "$created"$'\nkey-grants FAILED (could not be read)\nRESULT pass\nRESULT leak' "$out"; check exit 4 "$rc"

new_case principals-refused
echo FAIL >"$CASE/identities"
run
check stdout "$created"$'\nkey-grants FAILED (could not be read)\nRESULT pass\nRESULT leak' "$out"

# A deployment that finished has both identities, so a listing without one says nothing about its grants.
new_case both-identities-missing
: >"$CASE/set-principal"; : >"$CASE/identities"
run
check stdout "$created"$'\nkey-grants FAILED (0 of 2 identities found)\nRESULT pass\nRESULT leak' "$out"; check exit 4 "$rc"
for f in set-principal identities; do
  new_case "$f-missing"; : >"$CASE/$f"
  run
  check stdout "$created"$'\nkey-grants FAILED (1 of 2 identities found)\nRESULT pass\nRESULT leak' "$out"; check exit 4 "$rc"
  check "the other identity read" 1 "$(grep -c . "$CASE/reads")"
done
new_case stopped-after-the-create-with-both-missing
: >"$CASE/stop-at-apply-2"; : >"$CASE/set-principal"; : >"$CASE/identities"
run
check stdout "$created"$'\nkey-grants FAILED (0 of 2 identities found)\nRESULT not-tested\nRESULT leak' "$out"; check exit 4 "$rc"
new_case identity-missing-and-grant-left
: >"$CASE/identities"; echo /x/roleAssignments/1 >"$CASE/grants.1"
run
check stdout "$created"$'\nkey-grants FAILED (1 left, see key-grants.txt)\nRESULT pass\nRESULT leak' "$out"; check exit 4 "$rc"

# A create that fails may have stopped before the identities, or its rollback may have deleted them.
new_case create-failed-between-identities
: >"$CASE/apply-fails"; : >"$CASE/identities"
run
check stdout $'key-grants not checked (1 of 2 identities found)\nRESULT fail' "$out"; check exit 1 "$rc"

new_case create-failed-early
: >"$CASE/apply-fails"; : >"$CASE/set-principal"; : >"$CASE/identities"
run
check stdout $'key-grants not checked (no identities found)\nRESULT fail' "$out"; check exit 1 "$rc"
check "no reads" "" "$(cat "$CASE/reads")"

echo "encryption key tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
