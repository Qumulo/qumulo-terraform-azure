#!/usr/bin/env bash
# Streamed into `terraform apply` by terraform_data.hook_watch (hooks-watch.tf),
# which runs it concurrently with the cluster operation. Terraform itself shows
# only "Still creating..." meanwhile, so this prints what is happening:
#   - node VMs and the provisioner VM as they appear;
#   - the provisioner's status, from the deployment's App Configuration store,
#     whenever it changes;
#   - each VM's newest hook log line whenever it changes, so a boot script blocked
#     in a pre_run or post_run hook is visible. tools/hooks/watch-hooks.sh is the
#     standalone equivalent for any other terminal.
#
# Hooks log to the serial console as "[<hook_name>] message", where hook_name is
# the hook's file name with dashes as underscores (hooks/readme.md, "Hook
# contract"). WATCH_TAGS is the |-separated list of the wired hooks' names, empty
# when none is wired.
#
# Environment: WATCH_RG, WATCH_NODE_COUNT, WATCH_EXISTING_VMS (required);
# WATCH_TAGS; WATCH_APPCONFIG_SUFFIX (default io); WATCH_POLL_SECONDS (default
# 30), WATCH_QUIET_SECONDS (default 180), WATCH_UNSEEN_QUIET_SECONDS (default
# 600), WATCH_MAX_SECONDS (default 7200).
#
# Exits 0 whenever the apply may have succeeded, and 1 when the operation it
# watched failed. Terraform then records terraform_data.hook_watch as tainted, and
# the next apply, the retry, runs the watch again; the apply itself had already
# failed. A problem of the watch's own (no az, a listing that keeps failing) exits
# 0: it never fails a deploy. Terraform cannot report the operation's result until
# this local-exec ends, so the watch ends as soon as it knows the outcome:
#   - success: this operation's provisioner VM is gone and the nodes are there. The
#     provider removes it only after the operation succeeded;
#   - failure: the provisioner's status is an error, by the same words the provider
#     looks for, or the provider is rolling back: for 3 polls in a row, node VMs
#     this provider created are gone, or resources this operation added are gone
#     before its provisioner booted. Once the provisioner has run, a rebuild or a
#     scale-in removes old nodes on purpose, so there that is no rollback;
#   - failure: WATCH_MAX_SECONDS, the provider's own timeout window, has passed.
# Otherwise it ends, with exit 0, when nothing changed for WATCH_QUIET_SECONDS, or
# WATCH_UNSEEN_QUIET_SECONDS until every wired hook has logged. That window does not
# apply while the outcome is still certain to show: between the operation's first
# new resource and its provisioner, and while the provisioner's status can be read
# and is not final.

set -u

RG="${WATCH_RG:?}"
TAGS="${WATCH_TAGS:-}"
NODE_COUNT="${WATCH_NODE_COUNT:?}"
EXISTING="${WATCH_EXISTING_VMS:?}"
SUFFIX="${WATCH_APPCONFIG_SUFFIX:-io}"
POLL="${WATCH_POLL_SECONDS:-30}"
QUIET="${WATCH_QUIET_SECONDS:-180}"
UNSEEN_QUIET="${WATCH_UNSEEN_QUIET_SECONDS:-600}"
[ "$UNSEEN_QUIET" -lt "$QUIET" ] && UNSEEN_QUIET=$QUIET
MAX="${WATCH_MAX_SECONDS:-7200}"

if ! command -v az >/dev/null 2>&1; then
  echo "[hook-watch] az CLI not found on this machine; no progress will be shown (tools/hooks/watch-hooks.sh still works from a machine with az)"
  exit 0
fi

# read_boot_log <resource group> <vm> <file>: writes the VM's boot-diagnostics serial log to <file>.
# On failure it returns 1 (2 when the log does not exist yet) and sets BOOT_LOG_ERR to the reason (so
# call it directly, not in $(...)).
# `az vm boot-diagnostics get-boot-log` decodes the log as UTF-8 and fails outright on the invalid
# byte sequences a CNQ node's early boot leaves in it (systemd and kernel output interleaved), so this
# asks az for the log's address and downloads the bytes itself. The address carries a read-only SAS
# token: it goes to curl on stdin, never on a command line.
BOOT_LOG_ERR=""
read_boot_log() {
  local uri err
  BOOT_LOG_ERR=""
  err=$(mktemp)
  uri=$(az vm boot-diagnostics get-boot-log-uris -g "$1" -n "$2" \
    --query serialConsoleLogBlobUri -o tsv 2>"$err") || uri=""
  if [ -z "$uri" ]; then
    BOOT_LOG_ERR=$(az_reason "$err")
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  if ! command -v curl >/dev/null 2>&1; then
    BOOT_LOG_ERR="curl not found on this machine (needed to download the serial log)"
    return 1
  fi
  local code
  code=$(printf 'url = "%s"\n' "$uri" | curl -sS --max-time 60 -K - -o "$3" -w '%{http_code}' 2>/dev/null) || code=000
  case $code in
    200) ;;
    # A VM that has just been created has no serial log yet.
    404) BOOT_LOG_ERR="not written yet"; return 2 ;;
    *) BOOT_LOG_ERR="the serial log download failed (HTTP $code)"; return 1 ;;
  esac
}
# az_reason <stderr file>: a one-line reason from az's error output.
az_reason() {
  if grep -q -F 'retrieveBootDiagnosticsData' "$1"; then
    echo "the identity running this lacks Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action (tools/least-privilege grants it)"
  elif grep -q -F 'AuthorizationFailed' "$1"; then
    echo "not authorized: $(grep -m1 -o -E "perform action '[^']+'" "$1" || echo AuthorizationFailed)"
  elif grep -q -E "az login|AADSTS|expired" "$1"; then
    echo "az is not logged in or its login expired (run az login)"
  else
    sed -n -E '/^ERROR:/{s/^ERROR: *//;s/(.{1,200}).*/\1/;p;q;}' "$1" | grep . || echo "az failed"
  fi
}

STATE=$(mktemp -d)
trap 'rm -rf "$STATE"' EXIT

started=$(date +%s)
last_activity=$started
last_fingerprint=""
list_failures=0
# The quiet window in force, kept from the last poll for the polls whose listing fails.
quiet=$UNSEEN_QUIET
peak_added=0
peak_tagged=0
rollback_polls=0
gone_polls=0
current=""         # this operation's provisioner VM, once it exists
status=""
status_errors=0
status_failures=0
status_ok=0
completed=0

finish() {
  echo "[hook-watch] $2"
  exit "$1"
}

# read_status: prints the provisioner's status when it changed. The store is named after the deployment,
# as the provisioner is, and the provider resets the status before it launches the provisioner.
read_status() {
  [ -n "$current" ] || return 0
  local value deployment
  deployment=$(printf '%s' "${current%-provisioner}" | tr '[:upper:]' '[:lower:]')
  value=$(az appconfig kv show --endpoint "https://$deployment-deployment.azconfig.$SUFFIX" \
    --key last-run-status --auth-mode login --query value -o tsv 2>"$STATE/status.err") || value=""
  if [ -z "$value" ]; then
    status_failures=$((status_failures + 1))
    [ "$status_failures" -eq 10 ] && echo "[hook-watch] cannot read the provisioner's status: $(az_reason "$STATE/status.err")"
    return 0
  fi
  status_failures=0
  status_ok=1
  if [ "$value" != "$status" ]; then
    status=$value
    status_errors=0
    last_activity=$(date +%s)
    case $value in
      # Normal for the first minute, but the full text reads like a failure.
      "Waiting for node "*) echo "[hook-watch] provisioner: ${value%%. *}" ;;
      *) printf '%s\n' "[hook-watch] provisioner: $value" ;;
    esac
  fi
  completed=0
  case $value in
    "PROVISIONING COMPLETE") completed=1 ;;
    *Aborting* | *ERROR* | *FAILED*) status_errors=$((status_errors + 1)) ;;
  esac
  [ "$status_errors" -ge 2 ] && finish 1 "the provisioner failed; standing down (the next apply runs this watch again)"
  return 0
}

echo "[hook-watch] watching $RG${TAGS:+, and its boot logs for hook lines: $TAGS}"

while :; do
  # A listing that fails (throttling, a token refresh, the network) is not an empty group: skip
  # this poll rather than read it as a rollback.
  # A listing that keeps failing is reported once; the quiet and maximum windows still end the watch
  # (the plain quiet window once it has failed 3 times in a row: a missing right, not a blip).
  if ! resources=$(az resource list -g "$RG" --query "[].name" -o tsv 2>"$STATE/list.err") ||
    ! vms=$(az vm list -g "$RG" -d --query '[].[name, powerState, tags."qq:node_id"]' -o tsv 2>"$STATE/list.err"); then
    list_failures=$((list_failures + 1))
    [ "$list_failures" -eq 3 ] && echo "[hook-watch] cannot list $RG: $(az_reason "$STATE/list.err")"
    window=$quiet
    [ "$list_failures" -ge 3 ] && window=$QUIET
    if [ $(($(date +%s) - last_activity)) -ge "$window" ] || [ $(($(date +%s) - started)) -ge "$MAX" ]; then
      finish 0 "could not list $RG; standing down"
    fi
    sleep "$POLL"
    continue
  fi
  list_failures=0
  # Resource names only: provisioning states are left out, because once the cluster runs, its floating-IP
  # reconciler keeps updating NICs, which would look like activity forever.
  resources=$(printf '%s\n' "$resources" | sort -u)
  vms=$(printf '%s\n' "$vms" | sort)

  # tagged: node VMs this provider created. nodes adds adopted ones, which carry no tag: every VM but
  # a provisioner, an untagged VM named *-provisioner.
  read -r tagged nodes <<COUNTS
$(printf '%s\n' "$vms" | awk -F '\t' '
    $1 == "" { next }
    $3 != "" && $3 != "None" { tagged++; nodes++; next }
    $1 ~ /-provisioner$/ { next }
    { nodes++ }
    END { print tagged+0, nodes+0 }')
COUNTS
  provisioners=$(printf '%s\n' "$vms" | awk -F '\t' '($3 == "" || $3 == "None") && $1 ~ /-provisioner$/ { print $1 }')
  if [ ! -f "$STATE/first" ]; then
    # What was here before this operation. That can include provisioners kept by failed ones: a retried
    # create leaves the old one in place, a scale deletes it before it launches its own.
    printf '%s\n' "$resources" > "$STATE/first"
    printf '%s\n' "$provisioners" > "$STATE/old"
    peak_tagged=$tagged
  fi
  # An old provisioner that is gone is no longer old: the same name can come back as this operation's.
  grep -xF -e "$provisioners" "$STATE/old" > "$STATE/old.now" 2>/dev/null
  mv "$STATE/old.now" "$STATE/old"
  added=$(printf '%s\n' "$resources" | grep . | grep -c -vxF -f "$STATE/first" || true)

  if [ "$tagged" -gt "$peak_tagged" ]; then
    echo "[hook-watch] node VMs: $nodes created"
    peak_tagged=$tagged
  fi
  [ "$added" -gt "$peak_added" ] && peak_added=$added
  if [ -z "$current" ]; then
    current=$(printf '%s\n' "$provisioners" | grep . | grep -vxF -f "$STATE/old" | head -1)
    [ -n "$current" ] && echo "[hook-watch] provisioner VM created; it configures the cluster next"
  fi

  hook_lines=""
  unreadable=0
  [ -n "$TAGS" ] && for vm in $(printf '%s\n' "$vms" | awk -F '\t' '{print $1}'); do
    # -o with a bounded, control-character-terminated pattern: early boot logs
    # are one giant ANSI blob with no newlines, and a line-based grep would
    # return the whole blob.
    read_boot_log "$RG" "$vm" "$STATE/log"
    rc=$?
    # Consecutive read failures per VM: only a log that keeps failing counts as unreadable.
    if [ "$rc" -eq 1 ]; then
      fails=$(($(cat "$STATE/$vm.fails" 2>/dev/null || echo 0) + 1))
    else
      fails=0
    fi
    echo "$fails" > "$STATE/$vm.fails"
    [ "$fails" -ge 3 ] && unreadable=1
    [ "$rc" -eq 2 ] && continue
    if [ "$rc" -ne 0 ]; then
      # Each reason once per VM, so a missing right is reported, not repeated every poll.
      if [ "$BOOT_LOG_ERR" != "$(cat "$STATE/$vm.err" 2>/dev/null)" ]; then
        printf '%s' "$BOOT_LOG_ERR" > "$STATE/$vm.err"
        echo "[hook-watch] cannot read $vm's boot log: $BOOT_LOG_ERR"
      fi
      continue
    fi
    line=$(grep -aoE "\[(${TAGS})\][^[:cntrl:]\\\\]{0,300}" "$STATE/log" | tail -1 || true)
    [ -z "$line" ] && continue
    # Which wired hooks have logged anywhere so far (the quiet window below depends on it).
    grep -aoE "\[(${TAGS})\]" "$STATE/log" | sort -u >> "$STATE/seen"
    hook_lines="$hook_lines$vm=$line"$'\n'
    if [ "$line" != "$(cat "$STATE/$vm" 2>/dev/null)" ]; then
      printf '%s' "$line" > "$STATE/$vm"
      echo "[hook-watch] $vm: $line"
    fi
  done

  fingerprint=$(printf '%s\n%s\n%s' "$resources" "$vms" "$hook_lines" | cksum)
  if [ "$fingerprint" != "$last_fingerprint" ]; then
    last_fingerprint=$fingerprint
    last_activity=$(date +%s)
  fi

  read_status

  rollback=""
  if [ "$tagged" -lt "$peak_tagged" ] && { [ -z "$current" ] || [ "$EXISTING" -lt "$NODE_COUNT" ]; }; then
    rollback="node VMs were removed ($nodes of $NODE_COUNT remain)"
  elif [ -z "$current" ] && [ "$added" -lt "$peak_added" ]; then
    rollback="new resources are being removed from $RG"
  fi
  # Azure can leave a resource out of one listing, so a rollback counts only when 3 polls in a row show it.
  if [ -n "$rollback" ]; then rollback_polls=$((rollback_polls + 1)); else rollback_polls=0; fi
  [ "$rollback_polls" -ge 3 ] && finish 1 "$rollback: the operation is rolling back; standing down (the next apply runs this watch again)"

  if [ -n "$current" ] && ! printf '%s\n' "$provisioners" | grep -qxF -e "$current"; then
    gone_polls=$((gone_polls + 1))
    if [ -z "$rollback" ] && [ "$nodes" -ge "$NODE_COUNT" ] && { [ "$completed" -eq 1 ] || [ "$gone_polls" -ge 2 ]; }; then
      finish 0 "the provisioner VM was removed while the nodes remain: it finished; standing down"
    fi
  else
    gone_polls=0
  fi

  # The outcome is certain to show, so silence means nothing yet: see the header.
  hold=0
  if [ -z "$current" ]; then
    [ "$peak_added" -gt 0 ] && hold=1
  elif [ "$gone_polls" -eq 0 ] && [ "$completed" -eq 0 ] && [ "$status_ok" -eq 1 ] && [ "$status_failures" -lt 10 ]; then
    hold=1
  fi
  quiet=$QUIET
  # A boot log that keeps failing (a missing right, say) would hide every hook: no reason to wait longer.
  [ "$unreadable" -eq 0 ] && [ -n "$TAGS" ] && for tag in $(printf '%s' "$TAGS" | tr '|' ' '); do
    if ! grep -qxF "[$tag]" "$STATE/seen" 2>/dev/null; then
      quiet=$UNSEEN_QUIET
      break
    fi
  done
  # The provisioner's first statuses can take minutes: its VM boots, and Azure grants the right to read them.
  [ -n "$current" ] && [ "$status_ok" -eq 0 ] && quiet=$UNSEEN_QUIET
  if [ "$hold" -eq 0 ] && [ $(($(date +%s) - last_activity)) -ge "$quiet" ]; then
    finish 0 "nothing changed in $RG for ${quiet}s; standing down"
  fi
  if [ $(($(date +%s) - started)) -ge "$MAX" ]; then
    finish 1 "provider timeout window (${MAX}s) reached; standing down -- VMs still waiting keep logging to their boot-diagnostics serial logs (tools/hooks/watch-hooks.sh); the next apply runs this watch again"
  fi

  # Statuses can last only seconds, so they are read more often than the group is listed.
  waited=0
  while [ "$waited" -lt "$POLL" ]; do
    step=$((POLL - waited)); [ "$step" -gt 10 ] && step=10
    sleep "$step"
    waited=$((waited + step))
    [ "$waited" -lt "$POLL" ] && read_status
  done
done
