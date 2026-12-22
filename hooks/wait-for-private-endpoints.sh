# Block provisioning until the deployment's service names resolve to private
# addresses.
#
# For environments where the customer's own platform automation (a policy
# scraper, Infoblox automation, etc.) adds private endpoints and their DNS
# records to the deployment's storage accounts, Key Vault and/or App
# Configuration store some time after the provider creates them, and then
# disables public access. The cluster must not be created against the public
# addresses that are about to be closed. This PROVISIONER pre_run hook waits
# until every name of the services listed below resolves, from inside the VNet,
# to private IPv4 addresses only. It has no timeout of its own: the provider
# timeout of the running operation is the backstop, so the DNS automation must
# finish within the timeout of that operation: provider_create_timeout_minutes
# for the first create, provider_update_timeout_minutes for scale-out and node
# replacement (each defaults to provider_timeout_minutes).
#
# Wire it as the provisioner pre_run hook only (node hooks run in a separate
# script without the deployment variables, and the provisioner gate is
# sufficient: cluster create does not start until this releases):
#   provisioner_hooks_files = { pre_run_file = "wait-for-private-endpoints.sh", ... }
#
# Reads variables provision.sh assigns above its pre_run hook point:
# cluster_object_storage_uri (JSON array of the storage account endpoints),
# keyvault_uri, appconfig_endpoint. The storage names are taken from that list
# as the provider wrote them -- never derived here.
#
# Inlined verbatim into a bash -xe boot script (and kept safe under -o pipefail
# and -u): no shebang, no exit, and nothing may fail outside a condition
# context.

# =============================================================================
# SERVICES TO WAIT ON
#
# Space-separated, any of: storage keyvault appconfig. The default is
# "storage keyvault": the cluster cannot form without its storage accounts
# and Key Vault, while App Configuration is not on that critical path, so it
# is off unless you add it.
#
# List ONLY the services that YOUR OWN automation puts behind private
# endpoints, before or while the cluster is created. A listed service whose
# names never resolve privately blocks the deployment until the provider
# timeout.
#
#   - Do NOT list a service whose private endpoint this wrapper creates
#     (create_storage_private_endpoint, create_keyvault_private_endpoint,
#     create_appconfig_private_endpoint): the provider creates those endpoints
#     as its final step, after the cluster, so this hook would wait until the
#     create timeout.
#   - A bring-your-own vault (key_vault_id) belongs here only if it is behind a
#     private endpoint that your DNS serves.
#   - A service you leave public must not be listed.
#
# Change the default here, or assign wait_for_private_endpoints_services in an
# earlier hook of the same pre_run chain, e.g.
#     wait_for_private_endpoints_services="storage keyvault"
# An explicitly empty value ("") means wait on nothing; only an unset variable
# takes the default below.
# =============================================================================
wait_for_private_endpoints_services="${wait_for_private_endpoints_services-storage keyvault}"

# =============================================================================
# ADDRESS RANGES THAT COUNT AS PRIVATE
#
# Space-separated IPv4 CIDR ranges. A name is ready only when every IPv4
# address it resolves to falls inside one of them. The default covers the
# RFC 1918 ranges and 100.64.0.0/10 (shared address space, which Azure also
# accepts as private VNet space). If your VNets -- including a hub VNet that
# holds your private endpoints -- use other address space, add it here or
# assign wait_for_private_endpoints_private_ranges in an earlier hook, e.g.
#     wait_for_private_endpoints_private_ranges="10.0.0.0/8 100.64.0.0/10 203.0.113.0/24"
# Separate entries with spaces (commas, tabs and newlines work too). Invalid
# entries are logged and skipped. Only an unset variable takes the default: an
# explicitly empty value means no address counts as private, so every listed
# name waits until the provider timeout (logged as a WARNING). While waiting,
# the hook logs the address each pending name resolves to, so a private
# endpoint outside these ranges shows up in the log.
# =============================================================================
wait_for_private_endpoints_private_ranges="${wait_for_private_endpoints_private_ranges-10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10}"

wait_for_private_endpoints() {
  # Boot diagnostics always captures /dev/console; whether plain stdout
  # reaches the serial log depends on the image's journal config. Write the
  # wait lines to both (the wrapper's hook watch reads the tag from there).
  wait_for_private_endpoints_log() {
    echo "[wait_for_private_endpoints] $*"
    echo "[wait_for_private_endpoints] $*" 2>/dev/null > /dev/console || true
  }

  # Host part of a URL: drop the scheme, then any path or port.
  wait_for_private_endpoints_host() {
    printf '%s\n' "$1" | sed -e 's|^[A-Za-z][A-Za-z0-9+.-]*://||' -e 's|[/:?#].*$||'
  }

  # Dotted-quad IPv4 address to an integer; fails on anything else.
  wait_for_private_endpoints_ip4() {
    local a b c d
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a=$((10#${BASH_REMATCH[1]})) b=$((10#${BASH_REMATCH[2]})) c=$((10#${BASH_REMATCH[3]})) d=$((10#${BASH_REMATCH[4]}))
    [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ] || return 1
    echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
  }

  # Inside one of the private ranges parsed below (range_net/range_mask).
  wait_for_private_endpoints_is_private() {
    local ip i
    ip=$(wait_for_private_endpoints_ip4 "$1") || return 1
    for i in ${range_net[@]+"${!range_net[@]}"}; do
      if [ $(( ip & range_mask[i] )) -eq "${range_net[i]}" ]; then
        return 0
      fi
    done
    return 1
  }

  # Succeeds when the name resolves and EVERY IPv4 address returned is
  # private. getent may return several addresses and a client may connect to
  # any of them, so one public address keeps the name pending. IPv6 answers
  # are ignored (private endpoints serve IPv4); a name with no IPv4 answer is
  # unresolved. On failure, prints what the name resolved to.
  wait_for_private_endpoints_check() {
    local name="$1" addrs="" addr public=""
    addrs=$(getent ahosts "$name" 2>/dev/null \
      | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !seen[$1]++ { print $1 }') || true
    if [ -z "$addrs" ]; then
      echo "unresolved"
      return 1
    fi
    for addr in $addrs; do
      if ! wait_for_private_endpoints_is_private "$addr"; then
        public="$public${public:+,}$addr"
      fi
    done
    if [ -n "$public" ]; then
      echo "public $public (all: $(echo $addrs | tr ' ' ','))"
      return 1
    fi
    return 0
  }

  local services svc names="" storage_hosts="" host start pending npending ntotal reason
  local range ranges ranges_ok="" base len net xtrace=""
  local -a svc_list name_list range_list range_net range_mask

  # Commas, tabs and newlines separate entries as well as spaces.
  ranges="${wait_for_private_endpoints_private_ranges:-}"
  ranges="${ranges//[,$'\t'$'\n']/ }"
  read -r -a range_list <<< "$ranges" || true
  for range in ${range_list[@]+"${range_list[@]}"}; do
    base="${range%/*}" len="${range#*/}"
    if [ "$base" != "$range" ] && [[ "$len" =~ ^[0-9]{1,2}$ ]] && [ "$((10#$len))" -le 32 ] \
      && net=$(wait_for_private_endpoints_ip4 "$base"); then
      len=$((10#$len))
      range_mask+=( $(( len == 0 ? 0 : (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF )) )
      range_net+=( $(( net & range_mask[${#range_mask[@]} - 1] )) )
      ranges_ok="$ranges_ok $range"
    else
      wait_for_private_endpoints_log "WARNING: ignoring invalid private range '$range' (expected an IPv4 CIDR such as 100.64.0.0/10)"
    fi
  done
  if [ -z "$ranges_ok" ]; then
    wait_for_private_endpoints_log "WARNING: no valid private ranges; every listed name will count as public"
  fi
  wait_for_private_endpoints_log "private ranges:${ranges_ok:- <none>}"
  services="${wait_for_private_endpoints_services:-}"
  services="${services//[,$'\t'$'\n']/ }"
  wait_for_private_endpoints_log "services to wait on: ${services:-<none>}"

  # Split on whitespace without pathname expansion (a stray '*' stays a word).
  read -r -a svc_list <<< "$services" || true
  for svc in ${svc_list[@]+"${svc_list[@]}"}; do
    case "$svc" in
      storage)
        # cluster_object_storage_uri is a JSON array of account endpoints,
        # e.g. ["https://acct1.blob.core.windows.net",...]. No jq this early:
        # pull the hosts out with grep/sed.
        storage_hosts=$(printf '%s\n' "${cluster_object_storage_uri:-}" \
          | sed -e 's|\\/|/|g' \
          | grep -oE '[A-Za-z][A-Za-z0-9+.-]*://[^"/,:?#[:space:]]+' \
          | sed -e 's|^[^:]*://||' \
          | awk '!seen[$0]++') || true
        if [ -z "$storage_hosts" ]; then
          # Skip rather than block: with no names to check, waiting could only
          # end at the provider timeout, with nothing to act on.
          wait_for_private_endpoints_log "WARNING: storage requested but no storage endpoints found in cluster_object_storage_uri ('${cluster_object_storage_uri:-}'); NOT waiting for storage"
        else
          while read -r host; do
            names="$names $host"
          done <<< "$storage_hosts"
        fi
        ;;
      keyvault)
        if [ -n "${keyvault_uri:-}" ]; then
          host=$(wait_for_private_endpoints_host "$keyvault_uri") || true
          names="$names $host"
        else
          wait_for_private_endpoints_log "keyvault requested but keyvault_uri is empty; skipping keyvault"
        fi
        ;;
      appconfig)
        if [ -n "${appconfig_endpoint:-}" ]; then
          host=$(wait_for_private_endpoints_host "$appconfig_endpoint") || true
          names="$names $host"
        else
          wait_for_private_endpoints_log "appconfig requested but appconfig_endpoint is empty; skipping appconfig"
        fi
        ;;
      *)
        wait_for_private_endpoints_log "WARNING: ignoring unknown service '$svc' (valid: storage keyvault appconfig)"
        ;;
    esac
  done

  if [ -z "$names" ]; then
    wait_for_private_endpoints_log "no names to wait on; continuing"
    return 0
  fi

  read -r -a name_list <<< "$names" || true
  ntotal=${#name_list[@]}
  wait_for_private_endpoints_log "waiting for private resolution of $ntotal name(s):$names"
  start=$SECONDS

  # The boot script runs under -x. Tracing every lookup of every name each
  # round would put hundreds of KB per round into cloud-init-output.log (and
  # the provisioner log workspace), so the wait loop runs untraced; the log
  # lines above say what it does. The caller's -x is restored on release.
  case $- in *x*) xtrace=1; set +x ;; esac
  while : ; do
    pending=""
    npending=0
    for host in "${name_list[@]}"; do
      if ! reason=$(wait_for_private_endpoints_check "$host"); then
        pending="$pending${pending:+; }$host -> $reason"
        npending=$((npending + 1))
      fi
    done
    if [ "$npending" -eq 0 ]; then
      wait_for_private_endpoints_log "all $ntotal name(s) resolve privately after $((SECONDS - start))s; continuing"
      if [ -n "$xtrace" ]; then set -x; fi
      break
    fi
    wait_for_private_endpoints_log "$npending of $ntotal name(s) not private after $((SECONDS - start))s: $pending"
    sleep 30
  done
}
wait_for_private_endpoints
