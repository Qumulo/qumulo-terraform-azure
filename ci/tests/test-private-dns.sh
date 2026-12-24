#!/usr/bin/env bash
# Tests for the private endpoint and DNS checks of ci/lifecycle.sh.
#
# Each case runs the whole script with fakes of az, getent, curl, ip, git, terraform, setsid, sleep and date
# on PATH. What Azure holds is in the case directory, as az prints it: resources (the ids tagged for this
# run), endpoints, nics, group.<endpoint> (its DNS zone groups), records.<zone> and links.<zone> (what the
# destroy leaves there). dns holds what the runner's resolver knows, "<name> <address>" a line. A file
# <name>.after replaces <name> once the clock has reached the time in the file "later". A file
# fail holds text; every az call with that text in it fails, up to the time in "later" if there is one.
# The script gets TERM once the clock has reached the time in the file "stop".
#
# Usage: ci/tests/test-private-dns.sh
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
echo "$*" >>"$CASE/az"
now=$(cat "$CASE/clock") later=$(cat "$CASE/later" 2>/dev/null || echo 9999999)
if [ -f "$CASE/fail" ] && [[ "$*" == *"$(cat "$CASE/fail")"* ]] && [ "$now" -lt "$later" ]; then
  echo "refused" >&2; exit 1
fi
answer() { if [ -f "$CASE/$1.after" ] && [ "$now" -ge "$later" ]; then cat "$CASE/$1.after"; else cat "$CASE/$1"; fi; }
sub=00000000-0000-4000-8000-000000000001
case "$*" in
  "resource list -g main --query [?tags.ci_run=='123-1-"[mo]"'].id -o json") answer resources ;;
  "network private-endpoint list -g main -o json") answer endpoints ;;
  "network private-endpoint dns-zone-group list -g main --endpoint-name "*" -o json") answer "group.$8" ;;
  "network nic list -g main -o json") answer nics ;;
  "network private-dns record-set list --subscription $sub -g net -z "*" --query [].[type, name] -o tsv") answer "records.${10}" ;;
  "network private-dns link vnet list --subscription $sub -g net -z "*" --query [?name!='ci-prelink'].[type, name] -o tsv")
    answer "links.${11}" | grep -v "$(printf '\tci-prelink$')"; exit 0 ;;
  "network private-"*) echo "unexpected: $*" >&2; exit 2 ;;
  "network nsg list "*) echo '[{"name":"lpm3f-1-nsg","securityRules":[{"name":"AllowRestAPI","access":"Allow","sourceAddressPrefixes":["10.240.0.0/24"]}]}]' ;;
  "vm list "*) printf 'lpm3f-1-node-1\tid-1\n' ;;
  "vm boot-diagnostics "*) echo https://boot.invalid/log ;;
  "monitor log-analytics workspace list "*) echo 11111111-2222-3333-4444-555555555555 ;;
  *"lease acquire"*) echo 11111111-1111-1111-1111-111111111111 ;;
esac
EOF
cat >"$fakebin/getent" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$CASE/getent"
[ "$1" = ahostsv4 ] || exit 2
f=dns
[ -f "$CASE/dns.after" ] && [ "$(cat "$CASE/clock")" -ge "$(cat "$CASE/later")" ] && f=dns.after
awk -v n="$2" '$1 == n { print $2, "STREAM", n; print $2, "DGRAM"; print $2, "RAW"; found = 1 } END { exit found ? 0 : 2 }' "$CASE/$f"
EOF
# shellcheck disable=SC2016  # the fake expands this, not this script
printf '#!/bin/sh\necho "$4 dev eth0 src 10.240.1.4 uid 1000"\n' >"$fakebin/ip"
# shellcheck disable=SC2016  # the fake expands this, not this script
printf '#!/bin/sh\ncase "$*" in *audience=*) echo "{\\"value\\": \\"token\\"}" ;; esac\n' >"$fakebin/curl"
cat >"$fakebin/git" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" clone "*) mkdir -p "${@: -1}" ;;
  *" for-each-ref "*) echo refs/remotes/origin/main ;;
esac
exit 0
EOF
# shellcheck disable=SC2016  # the fake expands this, not this script
printf '#!/bin/sh\necho "$1" >>"$CASE/terraform"\necho "terraform_data.hook_watch[0] (local-exec): node VMs: 1 created"\n' >"$fakebin/terraform"
# Some installs of setsid reset PATH, which would run the real terraform.
# shellcheck disable=SC2016  # the fake expands this, not this script
printf '#!/bin/sh\nshift\nexec "$@"\n' >"$fakebin/setsid"
# The renewers of the lock and of the login token sleep for real, in the background.
cat >"$fakebin/sleep" <<'EOF'
#!/usr/bin/env bash
case "$1" in 15 | 240) exec /bin/sleep "$1" ;; esac
echo "$1" >>"$CASE/sleeps"
echo $(( $(cat "$CASE/clock") + $1 )) >"$CASE/clock"
# TERM, because a script started in the background ignores INT.
if [ -f "$CASE/stop" ] && [ "$(cat "$CASE/clock")" -ge "$(cat "$CASE/stop")" ]; then rm "$CASE/stop"; kill -TERM "$PPID"; fi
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
main=/subscriptions/00000000-0000-4000-8000-000000000000/resourceGroups/main/providers
zones=/subscriptions/00000000-0000-4000-8000-000000000001/resourceGroups/net/providers/Microsoft.Network/privateDnsZones
blob=privatelink.blob.core.windows.net vault=privatelink.vaultcore.azure.net store=privatelink.azconfig.io
switches=$'create_storage_private_endpoint = true\ncreate_keyvault_private_endpoint = true\ncreate_appconfig_private_endpoint = true\nblob_private_dns_zone_id = "'"$zones/$blob"$'"\n'
wrapper="${switches}keyvault_private_dns_zone_id = \"$zones/$vault\""$'\n'"appconfig_private_dns_zone_id = \"$zones/$store\""
provider="${switches}private_link_keyvault_dns_zone_id = \"$zones/$vault\""$'\n'"private_link_appconfig_dns_zone_id = \"$zones/$store\""

endpoint() { # $1 endpoint name, $2 type and name of its target, $3 host name, $4 address: adds all of them to the case
  local nic="$main/Microsoft.Network/networkInterfaces/$1.nic.0a1b"
  echo "$3 $4" >>"$CASE/dns"
  jq -n --arg i "$main/$2" '$i' >>"$CASE/resources.in"
  # Azure's lists do not agree on the case of an id.
  jq -n --arg i "$main/Microsoft.Network/privateEndpoints/$1" --arg n "$1" --arg t "${main,,}/$2" --arg nic "${nic^^}" \
    '{id: $i, name: $n, tags: {ci_run: "123-1-m"}, networkInterfaces: [{id: $nic}],
      privateLinkServiceConnections: [{privateLinkServiceId: $t, privateLinkServiceConnectionState: {status: "Approved"}}]}' >>"$CASE/endpoints.in"
  jq -n --arg i "$nic" --arg n "$1.nic.0a1b" --arg f "$3" --arg a "$4" \
    '{id: $i, name: $n, tags: null, virtualMachine: null, ipConfigurations: [
      {primary: false, privateIPAddressVersion: "IPv6", privateIPAddress: "fd00::1", privateLinkConnectionProperties: {fqdns: [$f]}},
      {primary: true, privateIPAddressVersion: "IPv4", privateIPAddress: $a, privateLinkConnectionProperties: {fqdns: [$f]}}]}' >>"$CASE/nics.in"
}
group() { # $1 endpoint, $2 state, $3 zone: its DNS zone group
  jq -n --arg s "$2" --arg z "$zones/$3" '[{name: "default", provisioningState: $s, privateDnsZoneConfigs: [{privateDnsZoneId: $z}]}]' >"$CASE/group.$1"
}
new_case() { # everything as it should be: five storage accounts, a vault and a store, each with an endpoint
  local i zone f
  case_name=$1; CASE="$work/$1"; mkdir -p "$CASE/tmp"; echo 1000000 >"$CASE/clock"
  : >"$CASE/sleeps"; : >"$CASE/getent"
  for i in 1 2 3 4 5; do
    endpoint "lpm3f-1-storage-endpoint-$i" "Microsoft.Storage/storageAccounts/lpm3f1f7d1nr$i" "lpm3f1f7d1nr$i.blob.core.windows.net" "10.240.0.2$i"
  done
  endpoint lpm3f-1-keyvault-endpoint Microsoft.KeyVault/vaults/lpm3f-1-kv lpm3f-1-kv.vault.azure.net 10.240.0.31
  endpoint lpm3f-1-appconfig-endpoint Microsoft.AppConfiguration/configurationStores/lpm3f-1-config lpm3f-1-config.azconfig.io 10.240.0.32
  group lpm3f-1-keyvault-endpoint Succeeded "$vault"
  group lpm3f-1-appconfig-endpoint Succeeded "$store"
  jq -n --arg i "$main/Microsoft.Compute/disks/data-1" '$i' >>"$CASE/resources.in"   # no kind that has endpoints
  jq -n '{id: "/x/lpm3f-1-node-1-nic", name: "lpm3f-1-node-1-nic", virtualMachine: {id: "/x/lpm3f-1-node-1"}, ipConfigurations: [
    {primary: true, privateIPAddress: "10.240.0.5"}, {primary: false, privateIPAddress: "10.240.0.6"}]}' >>"$CASE/nics.in"
  for f in resources endpoints nics; do jq -s . "$CASE/$f.in" >"$CASE/$f"; done
  for zone in $blob $vault $store; do
    printf 'Microsoft.Network/privateDnsZones/SOA\t@\n' >"$CASE/records.$zone"; : >"$CASE/links.$zone"
  done
}
edit() { jq "$2" "$CASE/$1" >"$CASE/$1.new" && mv "$CASE/$1.new" "$CASE/$1"; }   # $1 file, $2 jq program
run() { # $1 the private endpoint lines of the inputs, rest: lifecycle arguments; sets out (what the tests look at) and rc
  local id=00000000-0000-4000-8000-000000000000 inputs=$1
  shift
  env -i PATH="$fakebin:$PATH" CASE="$CASE" TMPDIR="$CASE/tmp" \
    LP_TFVARS=$'resource_group_name = "main"\nfloating_ip_count = 1\n'"$inputs" \
    LP_BACKEND='storage_account_name = "abcde"' ARM_CLIENT_ID=$id ARM_TENANT_ID=$id ARM_SUBSCRIPTION_ID=$id \
    ACTIONS_ID_TOKEN_REQUEST_URL=https://token.invalid/?x ACTIONS_ID_TOKEN_REQUEST_TOKEN=t \
    bash "$script" --auth "${lane:-msi}" --ref "$(printf 'a%.0s' {1..40})" --run-id 123 --attempt 1 \
    --log-dir "$CASE/log" --owner tester "$@" >"$CASE/out" 2>"$CASE/err"
  rc=$?
  out=$(grep -E '^(private-dns|destroy|leftovers|RESULT)' "$CASE/out" | sed -E 's/ +/ /')
}
calls() { grep -c -- "$1" "$CASE/az"; }
waited() { awk '{ s += $1 } END { print s + 0 }' "$CASE/sleeps"; }
ok() { echo "private-dns ok (7 endpoints approved, names resolve to them, after $1)"; }
failed() { printf 'private-dns FAILED after create (%s; see private-dns.txt)\nprivate-dns FAILED after tag-edit (%s; see private-dns.txt)\n%s\nRESULT fail' "$1" "$1" "$clean"; }
clean=$'destroy ok\nleftovers none in the deployment group\nleftovers none in the DNS zones'
passed="$(ok create)"$'\n'"$(ok tag-edit)"$'\n'"$clean"$'\nRESULT pass'

new_case wrapper-kind
run "$wrapper"
check stdout "$passed" "$out"; check exit 0 "$rc"; check waited 0 "$(waited)"
check "no zone group is asked for" 0 "$(calls dns-zone-group)"
check "every name, twice" 14 "$(wc -l <"$CASE/getent")"
check "the NICs of the endpoints do not disturb the other checks" 2 "$(grep -c -E '^(floats +ok \(1 |network-access +ok)' "$CASE/out")"
check "no name or address on stdout" 0 "$(grep -c -E 'lpm3f|10\.240|privatelink' "$CASE/out")"

new_case provider-kind
echo $'Microsoft.Network/privateDnsZones/virtualNetworkLinks\tci-prelink' | tee "$CASE/links.$vault" >"$CASE/links.$store"
run "$provider"
check stdout "$passed" "$out"; check exit 0 "$rc"
check "the zone groups of the vault and the store, twice" 4 "$(calls dns-zone-group)"

new_case after-every-step
run "$wrapper" --step replace --step zones=2
check stdout "$(ok create; ok tag-edit; ok replace; ok zones-2)"$'\n'"$clean"$'\nRESULT pass' "$out"

new_case one-service-only
edit endpoints 'map(select(.name | contains("keyvault")))'
run $'create_keyvault_private_endpoint = true\ncreate_storage_private_endpoint = false\nkeyvault_private_dns_zone_id = "'"$zones/$vault\""
check stdout "${passed//7 endpoints/1 endpoints}" "$out"; check "one zone" 1 "$(calls 'record-set list')"

new_case pending-connection
edit endpoints '.[2].privateLinkServiceConnections[0].privateLinkServiceConnectionState.status = "Pending"'
run "$wrapper" --step replace
check stdout "$(failed 'an endpoint is missing or not approved')" "$out"; check exit 1 "$rc"
check "two minutes each" 240 "$(waited)"
check "the log says which" 14 "$(grep -c $'^storage\tnot approved$' "$CASE/log/private-dns.txt")"

new_case missing-endpoint
edit endpoints 'map(select(.name | endswith("storage-endpoint-4") | not))'
run "$wrapper"
check stdout "$(failed 'an endpoint is missing or not approved')" "$out"

new_case account-not-listed-yet
cp "$CASE/resources" "$CASE/resources.after"; edit resources 'del(.[2])'; echo 1000040 >"$CASE/later"
run "$wrapper"
check stdout "$passed" "$out"; check waited 40 "$(waited)"

# These two are right again after the first check gave up, so that the test need not wait twice.
unresolved=${passed/"$(ok create)"/private-dns FAILED after create (a name does not resolve to its endpoint; see private-dns.txt)}
new_case wrong-address
cp "$CASE/dns" "$CASE/dns.after"; echo 1000601 >"$CASE/later"
sed -i 's/10.240.0.31/10.240.0.99/' "$CASE/dns"
run "$wrapper"
check stdout "${unresolved/RESULT pass/RESULT fail}" "$out"; check exit 1 "$rc"; check "ten minutes, then one more try" 620 "$(waited)"

new_case a-second-address
cp "$CASE/dns" "$CASE/dns.after"; echo 1000601 >"$CASE/later"
echo "lpm3f-1-config.azconfig.io 192.0.2.7" >>"$CASE/dns"
run "$wrapper"
check stdout "${unresolved/RESULT pass/RESULT fail}" "$out"

new_case answer-comes-later
cp "$CASE/dns" "$CASE/dns.after"; sed -i '/vault/d; s/10.240.0.32/192.0.2.7/' "$CASE/dns"; echo 1000400 >"$CASE/later"
run "$wrapper"
check stdout "$passed" "$out"; check waited 400 "$(waited)"

new_case stopped-while-it-waits   # the locks can't be read: two minutes for check_locked, then this check waits for a name
sed -i 's/10.240.0.31/10.240.0.99/' "$CASE/dns"; echo 'lock list' >"$CASE/fail"; echo 1000200 >"$CASE/stop"
run "$wrapper" --step deletion-protection
check stdout "$clean"$'\nRESULT not-tested' "$out"; check exit 3 "$rc"
check "the cleanup points at locks.stderr" 1 "$(grep -c '^protection-off  *not complete (see locks.stderr)$' "$CASE/out")"
check "every refused lock call is in it" "$(calls 'lock list')" "$(grep -c refused "$CASE/log/locks.stderr")"
check "the errors of this check hold none" "" "$(cat "$CASE/log/private-dns.stderr")"

for text in 'resource list -g main --query [?tags.ci_run=='"'123-1-m'"'].id' 'private-endpoint list' 'dns-zone-group list'; do
  new_case "read-fails-${text%% *}"
  echo "$text" >"$CASE/fail"
  run "$provider"
  check "stdout of $text" "$(failed 'could not be read')" "$out"
done

new_case nic-read-fails-for-a-while   # the node NICs are in the same listing, so only the first check sees it
echo 'network nic list' >"$CASE/fail"; echo 1000060 >"$CASE/later"
run "$wrapper"
check stdout "$passed" "$out"

for f in resources endpoints nics; do   # what a listing without read rights gives
  new_case "empty-$f"
  if [ "$f" = nics ]; then edit nics 'map(select(.virtualMachine))'; else echo '[]' >"$CASE/$f"; fi
  run "$wrapper"
  why='could not be read'; [ "$f" != endpoints ] || why='an endpoint is missing or not approved'
  check stdout "$(failed "$why")" "$out"
done

new_case zone-group-not-ready
group lpm3f-1-appconfig-endpoint Updating "$store"
run "$provider"
check stdout "$(failed 'a DNS zone group is missing or not ready')" "$out"

new_case zone-group-of-another-zone
group lpm3f-1-keyvault-endpoint Succeeded "$store"
run "$provider"
check stdout "$(failed 'a DNS zone group is missing or not ready')" "$out"

new_case no-zone-group
echo '[]' >"$CASE/group.lpm3f-1-keyvault-endpoint"
run "$provider"
check stdout "$(failed 'a DNS zone group is missing or not ready')" "$out"

new_case leftover-record
printf 'Microsoft.Network/privateDnsZones/A\tlpm3f1f7d1nr1\n' >>"$CASE/records.$blob"
run "$wrapper"
check stdout "${passed/none in the DNS zones/FOUND 1 in the DNS zones (see leftovers.tsv)}"$'\nRESULT leak' "$out"; check exit 4 "$rc"
check waited 180 "$(waited)"
check "leftovers file" "$blob"$'\tMicrosoft.Network/privateDnsZones/A\tlpm3f1f7d1nr1' "$(cat "$CASE/log/leftovers.tsv")"

new_case leftover-link
printf 'Microsoft.Network/privateDnsZones/virtualNetworkLinks\t%s\n' ci-prelink ci-prelink-2 net >"$CASE/links.$vault"
run "$provider"
check stdout "${passed/none in the DNS zones/FOUND 2 in the DNS zones (see leftovers.tsv)}"$'\nRESULT leak' "$out"; check exit 4 "$rc"

new_case record-goes-away-later
cp "$CASE/records.$blob" "$CASE/records.$blob.after"; echo 1000060 >"$CASE/later"
printf 'Microsoft.Network/privateDnsZones/A\tlpm3f1f7d1nr1\n' >>"$CASE/records.$blob"
run "$wrapper"
check stdout "$passed" "$out"; check waited 60 "$(waited)"; check "no leftovers file" "" "$(cat "$CASE/log/leftovers.tsv" 2>/dev/null)"

for text in 'record-set list' 'link vnet list'; do
  new_case "zone-read-fails-${text%% *}"
  echo "$text" >"$CASE/fail"
  run "$wrapper"
  check stdout "${passed/none in the DNS zones/UNKNOWN in the DNS zones (listing failed)}"$'\nRESULT leak' "$out"; check exit 4 "$rc"
done

new_case zone-listing-without-its-soa
: >"$CASE/records.$store"
run "$wrapper"
check stdout "${passed/none in the DNS zones/UNKNOWN in the DNS zones (listing failed)}"$'\nRESULT leak' "$out"

new_case runner-outside-the-network
sed -i 's/lpm3f/lpo3f/gI; s/123-1-m/123-1-o/' "$CASE/resources" "$CASE/endpoints" "$CASE/nics"
lane=oidc run "$wrapper"
check stdout "${passed//names resolve to them/names not checked}" "$out"; check "no lookup" "" "$(cat "$CASE/getent")"

for inputs in '' "${wrapper//true/false}"; do
  new_case "off-${#inputs}"
  edit nics 'map(select(.virtualMachine))'; echo '[]' >"$CASE/endpoints"
  run "$inputs"
  check stdout $'destroy ok\nleftovers none in the deployment group\nRESULT pass' "$out"; check exit 0 "$rc"
  check "no new call" "0 0 1" "$(calls 'network private-') $(wc -l <"$CASE/getent") $(calls 'resource list')"
done

new_case invalid-zone
run "${wrapper/$store/$store\/x}"
check "exit, and nothing on stdout" "3 " "$rc $(cat "$CASE/out")"

echo "private DNS tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
