#!/usr/bin/env bash
# Tests for hooks/wait-for-private-endpoints.sh.
#
# Each case builds a harness shaped like the provider's provisioner boot script: the variables
# provision.sh assigns above its pre_run hook point, optionally an earlier chained hook, then the
# hook text with carriage returns stripped (as the wrapper inlines it). The harness runs under
# `bash -xe` (the boot script's shell) and again under `bash -xeu -o pipefail`.
#
# getent and sleep are fakes on PATH. The fake getent answers from answers.<round> in the case
# directory (one line per name: `<name> <addr> [<addr>...]`; a name not listed is unresolved, and
# the newest file at or below the current round applies). The fake sleep advances the round and,
# past the case's round limit, ends the harness as hung.
#
# Usage: ci/tests/test-wait-for-private-endpoints.sh
# Needs only bash, coreutils, grep, sed and awk. Exit 0 when every check passes, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../.." && pwd)
hook="$repo/hooks/wait-for-private-endpoints.sh"
tag='[wait_for_private_endpoints]'

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fakebin="$work/bin"
mkdir -p "$fakebin"

cat > "$fakebin/getent" <<'EOF'
#!/usr/bin/env bash
# Fake getent: `getent ahosts|ahostsv4|hosts <name>` from $WFPE_CASE/answers.<round>.
dir="$WFPE_CASE"
mode="${1:-}"
name="${2:-}"
echo "$mode $name" >> "$WFPE_RUN/queries"
round=$(cat "$WFPE_RUN/round")
file=""
r=$round
while [ "$r" -ge 1 ]; do
  if [ -f "$dir/answers.$r" ]; then file="$dir/answers.$r"; break; fi
  r=$((r - 1))
done
[ -n "$file" ] || exit 2
line=$(awk -v n="$name" '$1 == n { print; exit }' "$file")
[ -n "$line" ] || exit 2
set -- $line
shift
first=1
for a in "$@"; do
  case "$mode" in
    ahosts|ahostsv4|ahostsv6)
      if [ "$first" = 1 ]; then printf '%-15s STREAM %s\n' "$a" "$name"; else printf '%-15s STREAM\n' "$a"; fi
      printf '%-15s DGRAM\n%-15s RAW\n' "$a" "$a"
      ;;
    hosts) printf '%-15s %s\n' "$a" "$name" ;;
    *) exit 1 ;;
  esac
  first=0
done
exit 0
EOF

cat > "$fakebin/sleep" <<'EOF'
#!/usr/bin/env bash
# Fake sleep: advance the round; past the limit, mark the run hung and fail, which ends the
# harness under -e (and the 60-second timeout ends it if the hook ever ignores the failure).
round=$(cat "$WFPE_RUN/round")
round=$((round + 1))
echo "$round" > "$WFPE_RUN/round"
echo "${1:-}" >> "$WFPE_RUN/sleeps"
if [ "$round" -gt "${WFPE_MAX_ROUNDS:-5}" ]; then
  echo hung > "$WFPE_RUN/hang"
  exit 99
fi
exit 0
EOF
chmod +x "$fakebin/getent" "$fakebin/sleep"

pass=0
fail=0
failures=()
case_name=""
case_dir=""
mode_label=""
max_rounds=5

# ---- case setup ------------------------------------------------------------------------------

new_case() {
  case_name="$1"
  case_dir="$work/cases/$1"
  mkdir -p "$case_dir"
  : > "$case_dir/preamble"
  max_rounds=5
}

# Variables (and any earlier hook text) placed above the hook, read from stdin.
preamble() { cat >> "$case_dir/preamble"; }

# answers <round>: DNS answers from that round on, read from stdin.
answers() { cat > "$case_dir/answers.$1"; }

# ---- running ---------------------------------------------------------------------------------

rc=0
out=""
run="$work/run"

run_hook() {
  local -a flags
  mode_label="$1"
  case "$1" in
    xe) flags=(-xe) ;;
    strict) flags=(-xeu -o pipefail) ;;
  esac
  rm -rf "$run"
  mkdir -p "$run"
  echo 1 > "$run/round"
  : > "$run/queries"
  : > "$run/sleeps"
  {
    cat "$case_dir/preamble"
    printf '# --- hooks/wait-for-private-endpoints.sh ---\n'
    tr -d '\r' < "$hook"
    cat <<'EOF'

for wfpe_v in names storage_hosts host addrs addr public services svc start pending npending ntotal reason range ranges ranges_ok base len net xtrace; do
  if [ -n "${!wfpe_v+x}" ]; then echo "WFPE_LEAKED $wfpe_v"; fi
done
case $- in *x*) echo WFPE_XTRACE_ON ;; *) echo WFPE_XTRACE_OFF ;; esac
echo WFPE_HARNESS_END
EOF
  } > "$run/harness.sh"
  env PATH="$fakebin:$PATH" WFPE_CASE="$case_dir" WFPE_RUN="$run" WFPE_MAX_ROUNDS="$max_rounds" \
    timeout 60 bash "${flags[@]}" "$run/harness.sh" > "$run/out" 2> "$run/err"
  rc=$?
  out=$(cat "$run/out")
}

# ---- assertions ------------------------------------------------------------------------------

ok() { pass=$((pass + 1)); }
bad() {
  fail=$((fail + 1))
  failures+=("$case_name [$mode_label]: $1")
  echo "  FAIL $case_name [$mode_label]: $1"
  echo "    --- stdout ---"
  sed 's/^/    /' "$run/out"
  echo "    --- last stderr lines ---"
  tail -n 5 "$run/err" | sed 's/^/    /'
}

sleeps() { wc -l < "$run/sleeps" | tr -d ' '; }

# Common to every run: no leaked generic globals, every hook line carries the tag.
check_common() {
  if grep -q '^WFPE_LEAKED' "$run/out"; then bad "leaked globals: $(grep '^WFPE_LEAKED' "$run/out" | tr '\n' ' ')"; else ok; fi
  if grep -v '^WFPE_' "$run/out" | grep -vF "$tag" | grep -q .; then bad "untagged output line(s)"; else ok; fi
  if grep -qF "$tag services to wait on:" "$run/out"; then ok; else bad "no service-list line"; fi
}

expect_released() {
  check_common
  if [ "$rc" -eq 0 ] && [ ! -f "$run/hang" ] && grep -q '^WFPE_HARNESS_END$' "$run/out"; then ok; else bad "expected release, got rc=$rc hang=$([ -f "$run/hang" ] && echo yes || echo no)"; return; fi
  if [ "$(sleeps)" -eq "$1" ]; then ok; else bad "expected $1 wait round(s), saw $(sleeps)"; fi
}

expect_blocked() {
  check_common
  if [ -f "$run/hang" ] && ! grep -q '^WFPE_HARNESS_END$' "$run/out"; then ok; else bad "expected the hook to keep waiting, got rc=$rc"; fi
}

expect_log() {
  if grep -qF -- "$1" "$run/out"; then ok; else bad "missing log text: $1"; fi
}

expect_no_log() {
  if grep -qF -- "$1" "$run/out"; then bad "unexpected log text: $1"; else ok; fi
}

expect_queried() {
  if awk '{print $2}' "$run/queries" | grep -qxF -- "$1"; then ok; else bad "never queried $1"; fi
}

expect_not_queried() {
  if awk '{print $2}' "$run/queries" | grep -qxF -- "$1"; then bad "queried $1"; else ok; fi
}

# The names queried are exactly these (order free).
expect_query_set() {
  local want got
  want=$(printf '%s\n' "$@" | sort -u)
  got=$(awk '{print $2}' "$run/queries" | sort -u)
  if [ "$want" = "$got" ]; then ok; else bad "queried names differ: want [$(echo $want)] got [$(echo $got)]"; fi
}

# Runs the case under both shells, then calls the named check function after each run.
each_mode() {
  local m
  for m in xe strict; do
    run_hook "$m"
    "$1"
  done
}

# ---- fixtures --------------------------------------------------------------------------------

std_vars() {
  preamble <<'EOF'
deployment_name="cnq-test"
cluster_object_storage_uri='["https://cnqtest1.blob.core.windows.net","https://cnqtest2.blob.core.windows.net"]'
cluster_persistent_capacity_limit="100"
keyvault_uri="https://cnqtest-kv.vault.azure.net/"
export appconfig_endpoint="https://cnqtest-ac.azconfig.io"
EOF
}

# The pre-default coverage: every service, set the way a user would, from an earlier hook.
all_services() {
  preamble <<'EOF'
# --- hooks/set-private-endpoint-services.sh ---
wait_for_private_endpoints_services="storage keyvault appconfig"
EOF
}

std_private() {
  cat <<'EOF'
cnqtest1.blob.core.windows.net 10.0.1.4
cnqtest2.blob.core.windows.net 10.0.1.5
cnqtest-kv.vault.azure.net 172.16.2.4
cnqtest-ac.azconfig.io 192.168.3.4
EOF
}

# ---- cases -----------------------------------------------------------------------------------

# The default list is "storage keyvault": App Configuration is not waited on, so a public
# App Configuration answer must not hold the hook.
new_case all_private
std_vars
std_private | sed 's/^cnqtest-ac.azconfig.io .*/cnqtest-ac.azconfig.io 52.1.2.4/' | answers 1
c() {
  expect_released 0
  expect_log "$tag services to wait on: storage keyvault"
  expect_no_log "$tag services to wait on: storage keyvault appconfig"
  expect_log "$tag waiting for private resolution of 3 name(s): cnqtest1.blob.core.windows.net cnqtest2.blob.core.windows.net cnqtest-kv.vault.azure.net"
  expect_log "$tag all 3 name(s) resolve privately after"
  expect_query_set cnqtest1.blob.core.windows.net cnqtest2.blob.core.windows.net cnqtest-kv.vault.azure.net
}
each_mode c

new_case public_then_private
all_services
std_vars
std_private | sed 's/^cnqtest1.blob.core.windows.net .*/cnqtest1.blob.core.windows.net 20.60.1.1/' | answers 1
std_private | answers 2
c() {
  expect_released 1
  expect_log "$tag 1 of 4 name(s) not private after"
  expect_log "cnqtest1.blob.core.windows.net -> public 20.60.1.1 (all: 20.60.1.1)"
  expect_log "$tag all 4 name(s) resolve privately after"
}
each_mode c

new_case stays_public_blocks
std_vars
std_private | sed 's/^cnqtest-kv.vault.azure.net .*/cnqtest-kv.vault.azure.net 52.1.2.3/' | answers 1
max_rounds=3
c() {
  expect_blocked
  expect_log "cnqtest-kv.vault.azure.net -> public 52.1.2.3"
  expect_no_log "resolve privately"
}
each_mode c

new_case unresolved_then_private
std_vars
std_private | grep -v '^cnqtest-kv' | answers 1
std_private | answers 3
c() {
  expect_released 2
  expect_log "cnqtest-kv.vault.azure.net -> unresolved"
}
each_mode c

new_case unlisted_service_left_public
std_vars
preamble <<'EOF'
wait_for_private_endpoints_services="storage,appconfig"
EOF
std_private | sed 's/^cnqtest-kv.vault.azure.net .*/cnqtest-kv.vault.azure.net 52.1.2.3/' | answers 1
c() {
  expect_released 0
  expect_log "$tag services to wait on: storage appconfig"
  expect_not_queried cnqtest-kv.vault.azure.net
}
each_mode c

new_case earlier_hook_excludes_appconfig
std_vars
preamble <<'EOF'
# --- hooks/set-private-endpoint-services.sh ---
wait_for_private_endpoints_services="storage keyvault"
EOF
std_private | grep -v '^cnqtest-ac' | answers 1
c() {
  expect_released 0
  expect_log "$tag services to wait on: storage keyvault"
  expect_not_queried cnqtest-ac.azconfig.io
  expect_log "$tag all 3 name(s) resolve privately"
}
each_mode c

new_case unknown_service_word
std_vars
preamble <<'EOF'
wait_for_private_endpoints_services="storage keyvualt"
EOF
std_private | answers 1
c() {
  expect_released 0
  expect_log "$tag WARNING: ignoring unknown service 'keyvualt' (valid: storage keyvault appconfig)"
  expect_query_set cnqtest1.blob.core.windows.net cnqtest2.blob.core.windows.net
}
each_mode c

new_case empty_keyvault_uri
all_services
std_vars
preamble <<'EOF'
keyvault_uri=""
EOF
std_private | grep -v '^cnqtest-kv' | answers 1
c() {
  expect_released 0
  expect_log "$tag keyvault requested but keyvault_uri is empty; skipping keyvault"
  expect_log "$tag all 3 name(s) resolve privately"
}
each_mode c

new_case variables_unset
all_services
# Under -u: storage list, Key Vault and App Configuration variables never assigned.
preamble <<'EOF'
deployment_name="cnq-test"
EOF
answers 1 < /dev/null
c() {
  expect_released 0
  expect_log "$tag WARNING: storage requested but no storage endpoints found"
  expect_log "$tag keyvault requested but keyvault_uri is empty; skipping keyvault"
  expect_log "$tag appconfig requested but appconfig_endpoint is empty; skipping appconfig"
  expect_log "$tag no names to wait on; continuing"
}
each_mode c

new_case azure_government
all_services
preamble <<'EOF'
deployment_name="cnq-gov"
cluster_object_storage_uri='["https://cnqgov1.blob.core.usgovcloudapi.net","https://cnqgov2.blob.core.usgovcloudapi.net"]'
cluster_persistent_capacity_limit="100"
keyvault_uri="https://cnqgov-kv.vault.usgovcloudapi.net/"
export appconfig_endpoint="https://cnqgov-ac.azconfig.azure.us"
EOF
answers 1 <<'EOF'
cnqgov1.blob.core.usgovcloudapi.net 52.127.1.1
cnqgov2.blob.core.usgovcloudapi.net 10.9.0.5
cnqgov-kv.vault.usgovcloudapi.net 10.9.0.6
cnqgov-ac.azconfig.azure.us 10.9.0.7
EOF
answers 2 <<'EOF'
cnqgov1.blob.core.usgovcloudapi.net 10.9.0.4
cnqgov2.blob.core.usgovcloudapi.net 10.9.0.5
cnqgov-kv.vault.usgovcloudapi.net 10.9.0.6
cnqgov-ac.azconfig.azure.us 10.9.0.7
EOF
c() {
  expect_released 1
  expect_query_set cnqgov1.blob.core.usgovcloudapi.net cnqgov2.blob.core.usgovcloudapi.net cnqgov-kv.vault.usgovcloudapi.net cnqgov-ac.azconfig.azure.us
  expect_not_queried cnqgov1.blob.core.windows.net
}
each_mode c

new_case names_taken_verbatim
all_services
# A long mixed-case deployment name (the provider lowercases, drops non-alphanumerics and
# truncates to 24) and naming-template accounts: the hook must use the URI list as given.
preamble <<'EOF'
deployment_name="Contoso-Prod-CNQ-EastUS2-Cluster-01-ABCDE"
cluster_object_storage_uri='["https://contosoprodcnqeastus2c1.blob.core.windows.net","https://stcontosocnq002.blob.core.windows.net"]'
cluster_persistent_capacity_limit="100"
keyvault_uri="https://kv-contoso-cnq.vault.azure.net/"
export appconfig_endpoint="https://ac-contoso-cnq.azconfig.io"
EOF
answers 1 <<'EOF'
contosoprodcnqeastus2c1.blob.core.windows.net 10.1.0.4
stcontosocnq002.blob.core.windows.net 10.1.0.5
kv-contoso-cnq.vault.azure.net 10.1.0.6
ac-contoso-cnq.azconfig.io 10.1.0.7
EOF
c() {
  expect_released 0
  expect_query_set contosoprodcnqeastus2c1.blob.core.windows.net stcontosocnq002.blob.core.windows.net kv-contoso-cnq.vault.azure.net ac-contoso-cnq.azconfig.io
  expect_not_queried ContosoProdCNQEastUS2Cluster01ABCDE1.blob.core.windows.net
}
each_mode c

new_case more_than_five_accounts
preamble <<'EOF'
deployment_name="cnq-big"
cluster_object_storage_uri='["https://cnqbig1.blob.core.windows.net","https://cnqbig2.blob.core.windows.net","https://cnqbig3.blob.core.windows.net","https://cnqbig4.blob.core.windows.net","https://cnqbig5.blob.core.windows.net","https://cnqbig6.blob.core.windows.net","https://cnqbig7.blob.core.windows.net"]'
cluster_persistent_capacity_limit="100"
wait_for_private_endpoints_services="storage"
EOF
{ for i in 1 2 3 4 5 6; do echo "cnqbig$i.blob.core.windows.net 10.2.0.$i"; done; } | answers 1
{ for i in 1 2 3 4 5 6 7; do echo "cnqbig$i.blob.core.windows.net 10.2.0.$i"; done; } | answers 2
c() {
  expect_released 1
  expect_log "$tag waiting for private resolution of 7 name(s):"
  expect_log "cnqbig7.blob.core.windows.net -> unresolved"
  expect_queried cnqbig7.blob.core.windows.net
}
each_mode c

new_case empty_storage_list
all_services
std_vars
preamble <<'EOF'
cluster_object_storage_uri='[]'
EOF
std_private | answers 1
c() {
  expect_released 0
  expect_log "$tag WARNING: storage requested but no storage endpoints found in cluster_object_storage_uri ('[]'); NOT waiting for storage"
  expect_query_set cnqtest-kv.vault.azure.net cnqtest-ac.azconfig.io
}
each_mode c

new_case empty_storage_only_service
preamble <<'EOF'
cluster_object_storage_uri=''
wait_for_private_endpoints_services="storage"
EOF
answers 1 < /dev/null
c() {
  expect_released 0
  expect_log "$tag WARNING: storage requested but no storage endpoints found"
  expect_log "$tag no names to wait on; continuing"
}
each_mode c

new_case escaped_slashes_in_uri_list
std_vars
preamble <<'EOF'
cluster_object_storage_uri='["https:\/\/cnqtest1.blob.core.windows.net","https:\/\/cnqtest2.blob.core.windows.net"]'
EOF
std_private | answers 1
c() {
  expect_released 0
  expect_queried cnqtest1.blob.core.windows.net
  expect_queried cnqtest2.blob.core.windows.net
}
each_mode c

new_case multiple_addresses_one_public
std_vars
std_private | sed 's/^cnqtest2.blob.core.windows.net .*/cnqtest2.blob.core.windows.net 10.0.1.5 20.60.9.9/' | answers 1
max_rounds=3
c() {
  expect_blocked
  expect_log "cnqtest2.blob.core.windows.net -> public 20.60.9.9 (all: 10.0.1.5,20.60.9.9)"
}
each_mode c

new_case multiple_addresses_then_all_private
std_vars
std_private | sed 's/^cnqtest2.blob.core.windows.net .*/cnqtest2.blob.core.windows.net 10.0.1.5 20.60.9.9/' | answers 1
std_private | sed 's/^cnqtest2.blob.core.windows.net .*/cnqtest2.blob.core.windows.net 10.0.1.5 10.0.1.6/' | answers 2
c() {
  expect_released 1
}
each_mode c

new_case ipv6_answers_ignored
std_vars
std_private | sed -e 's/^cnqtest1.blob.core.windows.net .*/cnqtest1.blob.core.windows.net 2001:db8::1 10.0.1.4/' | answers 1
c() {
  expect_released 0
}
each_mode c

new_case ipv6_only_is_unresolved
std_vars
std_private | sed -e 's/^cnqtest1.blob.core.windows.net .*/cnqtest1.blob.core.windows.net 2001:db8::1/' | answers 1
max_rounds=2
c() {
  expect_blocked
  expect_log "cnqtest1.blob.core.windows.net -> unresolved"
}
each_mode c

new_case private_range_edges
all_services
# 172.15/172.32 and 11.x are public; 172.31 and 192.168 private.
std_vars
answers 1 <<'EOF'
cnqtest1.blob.core.windows.net 172.15.0.1
cnqtest2.blob.core.windows.net 172.32.0.1
cnqtest-kv.vault.azure.net 11.0.0.1
cnqtest-ac.azconfig.io 192.169.0.1
EOF
answers 2 <<'EOF'
cnqtest1.blob.core.windows.net 172.31.255.1
cnqtest2.blob.core.windows.net 172.16.0.1
cnqtest-kv.vault.azure.net 10.255.0.1
cnqtest-ac.azconfig.io 192.168.0.1
EOF
c() {
  expect_released 1
  expect_log "$tag 4 of 4 name(s) not private after"
}
each_mode c

new_case shared_address_space_default
# 100.64.0.0/10 is private by default (Azure VNets may use it); its edges are not.
all_services
std_vars
answers 1 <<'EOF'
cnqtest1.blob.core.windows.net 100.63.255.255
cnqtest2.blob.core.windows.net 100.128.0.0
cnqtest-kv.vault.azure.net 100.64.0.1
cnqtest-ac.azconfig.io 100.127.255.254
EOF
answers 2 <<'EOF'
cnqtest1.blob.core.windows.net 100.64.10.4
cnqtest2.blob.core.windows.net 100.100.0.5
cnqtest-kv.vault.azure.net 100.64.0.1
cnqtest-ac.azconfig.io 100.127.255.254
EOF
c() {
  expect_released 1
  expect_log "$tag private ranges: 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10"
  expect_log "$tag 2 of 4 name(s) not private after"
  expect_log "cnqtest1.blob.core.windows.net -> public 100.63.255.255"
  expect_log "cnqtest2.blob.core.windows.net -> public 100.128.0.0"
  expect_log "$tag all 4 name(s) resolve privately after"
}
each_mode c

new_case custom_private_ranges
# An earlier hook replaces the ranges: a VNet on public-looking space. The default ranges no longer count.
std_vars
preamble <<'EOF'
wait_for_private_endpoints_private_ranges="203.0.113.0/24 198.51.100.7/32"
EOF
answers 1 <<'EOF'
cnqtest1.blob.core.windows.net 10.0.1.4
cnqtest2.blob.core.windows.net 203.0.113.9
cnqtest-kv.vault.azure.net 198.51.100.8
EOF
answers 2 <<'EOF'
cnqtest1.blob.core.windows.net 203.0.113.250
cnqtest2.blob.core.windows.net 203.0.113.9
cnqtest-kv.vault.azure.net 198.51.100.7
EOF
c() {
  expect_released 1
  expect_log "$tag private ranges: 203.0.113.0/24 198.51.100.7/32"
  expect_log "cnqtest1.blob.core.windows.net -> public 10.0.1.4"
  expect_log "cnqtest-kv.vault.azure.net -> public 198.51.100.8"
  expect_log "$tag all 3 name(s) resolve privately after"
}
each_mode c

new_case invalid_private_ranges
# Bad entries are logged and skipped; the valid one still applies.
std_vars
preamble <<'EOF'
wait_for_private_endpoints_private_ranges="10.0.0.0 300.1.0.0/16 10.0.0.0/33 abc 192.168.0.0/16"
EOF
answers 1 <<'EOF'
cnqtest1.blob.core.windows.net 192.168.1.4
cnqtest2.blob.core.windows.net 192.168.1.5
cnqtest-kv.vault.azure.net 192.168.1.6
EOF
c() {
  expect_released 0
  expect_log "$tag WARNING: ignoring invalid private range '10.0.0.0'"
  expect_log "$tag WARNING: ignoring invalid private range '300.1.0.0/16'"
  expect_log "$tag WARNING: ignoring invalid private range '10.0.0.0/33'"
  expect_log "$tag WARNING: ignoring invalid private range 'abc'"
  expect_log "$tag private ranges: 192.168.0.0/16"
}
each_mode c

new_case no_valid_private_ranges
# Nothing valid: say so loudly; every name counts as public, so the hook keeps waiting.
std_vars
preamble <<'EOF'
wait_for_private_endpoints_private_ranges="bogus"
EOF
std_private | answers 1
c() {
  expect_blocked
  expect_log "$tag WARNING: no valid private ranges; every listed name will count as public"
}
each_mode c

new_case ranges_separators
# Commas, tabs and newlines separate ranges like spaces; nothing after a newline is lost.
std_vars
preamble <<'EOF'
wait_for_private_endpoints_private_ranges="10.0.0.0/8,172.16.0.0/12
192.168.0.0/16	100.64.0.0/10"
EOF
answers 1 <<'EOF'
cnqtest1.blob.core.windows.net 192.168.1.4
cnqtest2.blob.core.windows.net 100.64.1.5
cnqtest-kv.vault.azure.net 172.16.2.4
EOF
c() {
  expect_released 0
  expect_log "$tag private ranges: 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10"
  expect_no_log "invalid private range"
}
each_mode c

new_case empty_private_ranges
# An explicitly empty list means nothing counts as private: warned, and the hook keeps waiting.
std_vars
preamble <<'EOF'
wait_for_private_endpoints_private_ranges=""
EOF
std_private | answers 1
c() {
  expect_blocked
  expect_log "$tag WARNING: no valid private ranges; every listed name will count as public"
  expect_log "$tag private ranges: <none>"
}
each_mode c

new_case wait_loop_untraced
# Under -x the wait loop runs untraced (no per-lookup trace), and -x is back on after release.
std_vars
std_private | sed 's/^cnqtest1.blob.core.windows.net .*/cnqtest1.blob.core.windows.net 52.1.2.3/' | answers 1
std_private | answers 2
c() {
  expect_released 1
  if grep -q 'getent ahosts' "$run/err"; then bad "wait loop lookups were traced"; else ok; fi
  expect_log "WFPE_XTRACE_ON"
}
each_mode c

new_case empty_services_list
# An earlier hook explicitly asks for nothing: no wait, not the default list.
std_vars
preamble <<'EOF'
wait_for_private_endpoints_services=""
EOF
answers 1 < /dev/null
c() {
  expect_released 0
  expect_log "$tag services to wait on: <none>"
  expect_log "$tag no names to wait on; continuing"
  expect_query_set
}
each_mode c

new_case glob_service_word
# A glob character in the list is a word, not a pattern against the working directory.
std_vars
preamble <<'EOF'
cd "$WFPE_RUN"
wait_for_private_endpoints_services="storage *"
EOF
std_private | answers 1
c() {
  expect_released 0
  expect_log "$tag WARNING: ignoring unknown service '*' (valid: storage keyvault appconfig)"
  expect_no_log "ignoring unknown service 'harness.sh'"
  expect_query_set cnqtest1.blob.core.windows.net cnqtest2.blob.core.windows.net
}
each_mode c

# ---- static checks ---------------------------------------------------------------------------

case_name=static
mode_label=-
: > "$run/out"; : > "$run/err"
if bash -n "$hook"; then ok; else bad "bash -n failed"; fi
if bash "$repo/tools/validate-hooks.sh" "$hook" > "$run/out" 2> "$run/err"; then ok; else bad "validate-hooks.sh rejected the hook"; fi
chain=("$hook")
for f in wait-for-provisioning-complete.sh wait-for-rhel-entitlement.sh; do
  if [ -f "$repo/hooks/$f" ]; then chain+=("$repo/hooks/$f"); fi
done
if bash "$repo/tools/validate-hooks.sh" "${chain[@]}" > "$run/out" 2> "$run/err"; then ok; else bad "validate-hooks.sh rejected the shipped chain"; fi

echo
echo "wait-for-private-endpoints tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
