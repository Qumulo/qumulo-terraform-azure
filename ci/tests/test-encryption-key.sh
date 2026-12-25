#!/usr/bin/env bash
# Tests for the encryption-key and key-grants checks of ci/lifecycle.sh.
#
# Each case runs the whole script with fakes of az, curl, ip, git, terraform, setsid, sleep and date on
# PATH. The fake az answers from files in the case directory: ids, set, set-principal, disks, accounts,
# identity-principal, own-<kind> for the identities the cluster made, and grants-<object ID>.<n> for the
# <n>th read of that identity's role assignments, or the newest file below it. A file that says FAIL
# fails the command, and one that says NotFound followed by an error code fails it with that error.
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
answer() {
  # The text of a failed login, which also says "was not found".
  ! grep -q '^FAIL$' "$CASE/$1" || { echo "ERROR: AADSTS700016: Application with identifier 'x' was not found in the directory" >&2; exit 1; }
  ! grep -q '^NotFound ' "$CASE/$1" || { echo "ERROR: ($(cut -d ' ' -f 2 "$CASE/$1")) x was not found." >&2; exit 3; }
  cat "$CASE/$1"
}
case "$*" in
  "vm list "*"[?starts_with(name, 'lpm3f-1-')].identity.principalId"*) answer own-vms ;;
  "vm list "*) answer ids ;;
  "disk-encryption-set list "*"[?starts_with(name, 'lpm3f-1-')].identity.principalId"*) answer own-sets ;;
  "disk-encryption-set show --ids $SET_ID --query identity.principalId -o tsv") answer set-principal ;;
  "disk-encryption-set show --ids $SET_ID -o json") answer set ;;
  "disk list -g main-search "*) answer search-disks ;;
  "disk list "*) answer disks ;;
  "storage account list "*) answer accounts ;;
  "identity list "*"[?starts_with(name, 'lpm3f-1-')].principalId"*) answer own-identities ;;
  "identity show --ids $IDENTITY_ID --query principalId -o tsv") answer identity-principal ;;
  "rest "*"vaults/My-Vault/providers/Microsoft.Authorization/roleAssignments?"*)
    who="$*"; who=${who#*principalId%20eq%20\'}; who=${who%%\'*}
    echo "$who" >>"$CASE/reads"
    n=$(grep -c -x "$who" "$CASE/reads")
    while [ "$n" -ge 1 ]; do [ -f "$CASE/grants-$who.$n" ] && { answer "grants-$who.$n"; exit; }; n=$((n - 1)); done ;;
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
set_id="$sub/Other/providers/Microsoft.Compute/diskEncryptionSets/my-set"
identity_id="$sub/Other/providers/Microsoft.ManagedIdentity/userAssignedIdentities/my-storage-identity"
keys=$'\n'"key_vault_key_id = \"$key\""$'\n'"disk_encryption_set_id = \"$set_id\""$'\n'"storage_encryption_identity_id = \"$identity_id\""
crypto=e147488a-f6f5-4113-8e2d-b22465e65bf6 reader=acdd72a7-3385-48ef-bd42-f606fba81ae7
grants() { # $@: role GUIDs, as "az rest" lists them
  local role
  for role in "$@"; do printf '%s\t%s\n' "/x/roleDefinitions/$role" "/x/roleAssignments/$role"; done
}
set_with_key() { jq -n --arg id "$set_id" --arg url "$1" '{id: $id, activeKey: {keyUrl: $url}}' >"$CASE/set"; }
disk() { jq -n --arg vm "$1" --arg n "$2" --arg s "$3" '{name: $n, managedBy: ("/x/virtualMachines/" + $vm), encryption: {diskEncryptionSetId: (if $s == "" then null else $s end)}}'; }
account() { # $1 name, $2 key source, $3 key name, $4 run, $5 identity
  jq -n --arg n "$1" --arg s "$2" --arg k "$3" --arg t "${4:-123-1-m}" --arg i "${5:-${identity_id,,}}" '{name: $n, tags: {ci_run: $t}, encryption: {keySource: $s,
    encryptionIdentity: (if $s == "Microsoft.Storage" then null else {encryptionUserAssignedIdentity: $i} end),
    keyVaultProperties: (if $s == "Microsoft.Storage" then null else {keyVaultUri: "https://my-vault.vault.azure.net/", keyName: $k} end)}}'
}
good_disks() { for n in 1 2 3; do disk "$d-node-$n" "os-$n" "$set_id"; disk "$d-node-$n" "data-$n" "${set_id^^}"; done; }
new_case() { # a cluster of three nodes that uses the key everywhere
  local n
  case_name=$1; CASE="$work/$1"; mkdir -p "$CASE/tmp"; echo 1000000 >"$CASE/clock"; : >"$CASE/sleeps"; : >"$CASE/reads"
  for n in 1 2 3; do printf '%s\tid-%s\n' "$d-node-$n" "$n"; done >"$CASE/ids"
  set_with_key https://my-vault.vault.azure.net/keys/my-key/0123456789abcdef
  good_disks | jq -s . >"$CASE/disks"
  { account sta Microsoft.Keyvault my-key; account stb Microsoft.Keyvault my-key; } | jq -s . >"$CASE/accounts"
  echo principal-1 >"$CASE/set-principal"; grants "$crypto" "$reader" >"$CASE/grants-principal-1.1"
  echo principal-2 >"$CASE/identity-principal"; grants "$crypto" >"$CASE/grants-principal-2.1"
  : >"$CASE/own-vms"; : >"$CASE/own-sets"; : >"$CASE/own-identities"
}
run() { # sets out (the two checks and RESULT) and rc
  local id=00000000-0000-4000-8000-000000000000
  env -i PATH="$fakebin:$PATH" CASE="$CASE" SET_ID="$set_id" IDENTITY_ID="$identity_id" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 0'"$keys" \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    bash "$script" --auth msi --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester "$@" >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(grep -E '^(encryption-key|key-grants|RESULT)' "$CASE/out" | sed -E 's/ +/ /')
}
created='encryption-key ok (6 disks, 2 storage accounts)'
kept='key-grants ok (supplied set and identity kept, nothing else left)'
bad() { printf 'encryption-key FAILED (%s)\n%s\nRESULT fail' "$1" "$kept"; }

new_case key-used-everywhere
run
check stdout "$created"$'\n'"$kept"$'\nRESULT pass' "$out"; check exit 0 "$rc"
check "no IDs printed" "" "$(grep -i -E 'my-vault|my-key|principal-|subscriptions' "$CASE/out")"
check "the roles of the set and the identity read" $'principal-1\nprincipal-2' "$(sort -u "$CASE/reads")"
check "read once Azure's list has caught up" 180 "$(awk '{ s += $1 } END { print s }' "$CASE/sleeps")"
check "log hashed" 1 "$(grep -c ' encryption-key.txt$' "$CASE/log/MANIFEST.sha256")"

new_case after-a-step-too
run --step nodes=4
check stdout "$created"$'\n'"$created"$'\n'"$kept"$'\nRESULT pass' "$out"

new_case no-key-no-checks
keys='' run
check stdout "RESULT pass" "$out"; check "no reads" "" "$(cat "$CASE/reads")"

# All three IDs or none.
for id in "$key" "$set_id" "$identity_id"; do
  new_case "without-${id##*/}"
  keys=$(grep -v -F "$id" <<<"$keys") run
  check stdout "" "$out"; check exit 3 "$rc"; check "nothing started" "" "$(cat "$CASE/out")"
  check message "lifecycle: LP_TFVARS must set key_vault_key_id, disk_encryption_set_id and storage_encryption_identity_id together" "$(cat "$CASE/err")"
done

new_case disk-without-the-set
{ good_disks; disk "$d-node-2" data-9 ""; } | jq -s . >"$CASE/disks"
run
check stdout "$(bad 'disks, see encryption-key.txt')" "$out"; check exit 1 "$rc"

new_case provisioner-disk-without-the-set
{ good_disks; disk "$d-provisioner" os ""; } | jq -s . >"$CASE/disks"
run
check stdout "$(bad 'disks, see encryption-key.txt')" "$out"

new_case set-with-another-key
set_with_key https://my-vault.vault.azure.net/keys/my-key-2/0123456789abcdef
run
check stdout "$(bad 'disks, see encryption-key.txt')" "$out"

new_case set-with-another-vault
set_with_key https://my-vault-2.vault.azure.net/keys/my-key/0123456789abcdef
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

new_case account-with-another-identity
{ account sta Microsoft.Keyvault my-key; account stb Microsoft.Keyvault my-key 123-1-m "$identity_id-2"; } | jq -s . >"$CASE/accounts"
run
check stdout "$(bad 'storage accounts, see encryption-key.txt')" "$out"

# The package storage account of an air-gapped deployment, and another run's account.
new_case accounts-not-checked
{ account sta Microsoft.Keyvault my-key; account stb Microsoft.Keyvault my-key; account lpm3f1abc123stg Microsoft.Storage ''
  account other Microsoft.Storage '' 999-1-m; } | jq -s . >"$CASE/accounts"
run
check stdout "$created"$'\n'"$kept"$'\nRESULT pass' "$out"

# The NeuralSearch VM is in a resource group of its own.
search=$'\nns_provision = true'
new_case search-disk
disk "$d-search" os "${set_id^^}" | jq -s . >"$CASE/search-disks"
keys+=$search run
check stdout "encryption-key ok (7 disks, 2 storage accounts)"$'\n'"$kept"$'\nRESULT pass' "$out"; check exit 0 "$rc"

new_case search-disk-without-the-set
disk "$d-search" os "" | jq -s . >"$CASE/search-disks"
keys+=$search run
check stdout "$(bad 'disks, see encryption-key.txt')" "$out"; check exit 1 "$rc"

for answer in '[]' FAIL; do
  new_case "search-disk-$answer"; echo "$answer" >"$CASE/search-disks"
  keys+=$search run
  check stdout "$(bad 'could not be read')" "$out"
done

for f in disks accounts; do
  new_case "$f-empty"; echo '[]' >"$CASE/$f"
  run
  check stdout "$(bad 'could not be read')" "$out"
done
for f in set disks accounts; do
  new_case "$f-refused"; echo FAIL >"$CASE/$f"
  run
  check stdout "$(bad 'could not be read')" "$out"
done

leftover() { # $1 the key-grants line, $2 RESULT: a run whose cluster worked
  printf '%s\nkey-grants FAILED (%s)\nRESULT %s' "$created" "$1" "$2"
}
gone='supplied set, identity or role gone, see key-grants.txt'

# Every kind of identity that the cluster can make.
for f in vms sets identities; do
  new_case "own-$f-without-a-role"; echo own-1 >"$CASE/own-$f"
  run
  check stdout "$created"$'\n'"$kept"$'\nRESULT pass' "$out"; check "its roles read" 1 "$(grep -c own-1 "$CASE/reads")"

  new_case "own-$f-with-a-role"; echo own-1 >"$CASE/own-$f"; grants "$crypto" >"$CASE/grants-own-1.1"
  run
  check stdout "$(leftover '1 left, see key-grants.txt' $'pass\nRESULT leak')" "$out"; check exit 4 "$rc"
  check "log hashed" 1 "$(grep -c ' key-grants.txt$' "$CASE/log/MANIFEST.sha256")"

  new_case "own-$f-refused"; echo FAIL >"$CASE/own-$f"
  run
  check stdout "$(leftover 'could not be read' $'pass\nRESULT leak')" "$out"; check exit 4 "$rc"
done

new_case own-role-listed-for-a-while
echo own-1 >"$CASE/own-sets"; grants "$crypto" >"$CASE/grants-own-1.1"; : >"$CASE/grants-own-1.3"
run
check stdout "$created"$'\n'"$kept"$'\nRESULT pass' "$out"; check exit 0 "$rc"

for f in set-principal identity-principal; do
  for code in ResourceNotFound ResourceGroupNotFound; do
    new_case "$f-gone-$code"; echo "NotFound $code" >"$CASE/$f"
    run
    check stdout "$(leftover "$gone" fail)" "$out"; check exit 1 "$rc"
  done

  new_case "$f-refused"; echo FAIL >"$CASE/$f"
  run
  check stdout "$(leftover 'could not be read' $'pass\nRESULT leak')" "$out"; check exit 4 "$rc"
  check "nothing listed as gone" "" "$(cat "$CASE/log/key-grants.txt" 2>/dev/null)"
done
new_case set-without-reader
grants "$crypto" >"$CASE/grants-principal-1.1"
run
check stdout "$(leftover "$gone" fail)" "$out"; check exit 1 "$rc"
check "role named" 1 "$(grep -c "disk-encryption-set's role $reader" "$CASE/log/key-grants.txt")"
new_case set-without-crypto
grants "$reader" >"$CASE/grants-principal-1.1"
run
check stdout "$(leftover "$gone" fail)" "$out"; check exit 1 "$rc"
new_case identity-without-a-role
: >"$CASE/grants-principal-2.1"
run
check stdout "$(leftover "$gone" fail)" "$out"; check exit 1 "$rc"

new_case roles-refused
echo FAIL >"$CASE/grants-principal-1.1"
run
check stdout "$(leftover 'could not be read' $'pass\nRESULT leak')" "$out"; check exit 4 "$rc"

new_case left-and-gone
echo own-1 >"$CASE/own-sets"; grants "$crypto" >"$CASE/grants-own-1.1"; echo "NotFound ResourceNotFound" >"$CASE/identity-principal"
run
check stdout "$(leftover '1 left, see key-grants.txt' "x" | sed '$d')"$'\n'"key-grants FAILED ($gone)"$'\nRESULT fail\nRESULT leak' "$out"; check exit 4 "$rc"

# A create that fails must leave the supplied ones alone too.
new_case create-failed
: >"$CASE/apply-fails"
run
check stdout "$kept"$'\nRESULT fail' "$out"; check exit 1 "$rc"
new_case create-failed-and-role-gone
: >"$CASE/apply-fails"; : >"$CASE/grants-principal-2.1"
run
check stdout "key-grants FAILED ($gone)"$'\nRESULT fail' "$out"; check exit 1 "$rc"
new_case stopped-after-the-create-and-role-gone
: >"$CASE/stop-at-apply-2"; : >"$CASE/grants-principal-2.1"
run
check stdout "$(leftover "$gone" fail)" "$out"; check exit 1 "$rc"

echo "encryption key tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
