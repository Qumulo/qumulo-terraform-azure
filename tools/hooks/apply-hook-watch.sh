#!/usr/bin/env bash
# Streamed into `terraform apply` by terraform_data.hook_watch (hooks-watch.tf),
# which runs it concurrently with the cluster create. Prints each VM's newest
# hook log line whenever it changes, so a boot script blocked in a pre_run or
# post_run hook is visible in the apply output itself. tools/hooks/watch-hooks.sh
# is the standalone equivalent for any other terminal.
#
# Hooks log to the serial console as "[<hook_name>] message", where hook_name is
# the hook's file name with dashes as underscores (hooks/readme.md, "Hook
# contract"). WATCH_TAGS is the |-separated list of the wired hooks' names.
#
# Environment: WATCH_RG, WATCH_TAGS, WATCH_NODE_COUNT, WATCH_EXISTING_VMS
# (required); WATCH_POLL_SECONDS (default 30), WATCH_QUIET_SECONDS (default
# 180), WATCH_UNSEEN_QUIET_SECONDS (default 600), WATCH_MAX_SECONDS (default
# 7200).
#
# Exits 0 whenever the apply may have succeeded, and 1 when the operation it
# watched rolled back or ran out the provider's window. Terraform then records
# terraform_data.hook_watch as tainted, and the next apply, the retry, runs the
# watch again; the apply itself had already failed. When the watch has stood down
# before the failure, nothing is tainted and the retry runs unwatched. A problem of the watch's own
# (no az, a listing that keeps failing) exits 0: it never fails a deploy.
# Terraform cannot report a failed cluster create until this local-exec ends, so
# the watch ends as soon as the deployment stops moving:
#   - at once when WATCH_EXISTING_VMS >= WATCH_NODE_COUNT: every node already
#     exists, this apply boots no VM (a no-op apply, a settings change);
#   - (exit 1) when, for 3 polls in a row, node VMs this provider created are gone,
#     or resources are gone while no VM exists: the provider is rolling back. It
#     keeps the provisioner VM for debugging, so that VM does not count;
#   - at once when the provisioner VM disappears with WATCH_NODE_COUNT nodes still
#     there: the provider removes it only after the operation succeeded. One that
#     was there from the start, kept by an earlier failure, does not count;
#   - when nothing changed for WATCH_QUIET_SECONDS -- no resource added to or
#     removed from the group, no VM power-state change, no new hook line
#     (hooks must log at least once a minute while they wait); after the last
#     hook releases, this ends the watch while the cluster forms. Until every
#     wired hook has logged at least once the window is
#     WATCH_UNSEEN_QUIET_SECONDS instead: VMs can sit for minutes with nothing
#     changing before a hook starts (a post_run hook, or a provisioner hook
#     during cluster formation), and the watch must still be there for it
#     (not when a boot log or the listing fails 3 polls in a row, which
#     would hide every hook);
#   - at WATCH_MAX_SECONDS, the provider's own timeout window (exit 1): on a
#     timed-out create a hook waits forever, still refreshing its console line.

set -u

RG="${WATCH_RG:?}"
TAGS="${WATCH_TAGS:?}"
NODE_COUNT="${WATCH_NODE_COUNT:?}"
EXISTING="${WATCH_EXISTING_VMS:?}"
POLL="${WATCH_POLL_SECONDS:-30}"
QUIET="${WATCH_QUIET_SECONDS:-180}"
UNSEEN_QUIET="${WATCH_UNSEEN_QUIET_SECONDS:-600}"
[ "$UNSEEN_QUIET" -lt "$QUIET" ] && UNSEEN_QUIET=$QUIET
MAX="${WATCH_MAX_SECONDS:-7200}"

if ! command -v az >/dev/null 2>&1; then
  echo "[hook-watch] az CLI not found on this machine; apply-side hook watch disabled (tools/hooks/watch-hooks.sh still works from a machine with az)"
  exit 0
fi
if [ "${EXISTING:-0}" -ge "$NODE_COUNT" ] 2>/dev/null; then
  echo "[hook-watch] all $NODE_COUNT nodes already exist in $RG; this apply boots no VM, nothing to watch"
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
peak_resources=0
peak_tagged=0
peak_provisioners=0
old_provisioner=""
rollback_polls=0
list_failures=0
# The quiet window in force, kept from the last poll for the polls whose listing fails.
quiet=$UNSEEN_QUIET
echo "[hook-watch] watching boot logs in $RG for hook lines: $TAGS"

while :; do
  # Resource names only: while the provider is building, the set grows every
  # minute or so, and a rollback shrinks it. Provisioning states are left out --
  # once the cluster runs, its floating-IP reconciler keeps updating NICs, which
  # would look like activity forever.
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
      echo "[hook-watch] could not list $RG; standing down"
      exit 0
    fi
    sleep "$POLL"
    continue
  fi
  list_failures=0
  resources=$(printf '%s\n' "$resources" | sort)
  resource_count=$(printf '%s' "$resources" | grep -c . || true)
  vms=$(printf '%s\n' "$vms" | sort)
  vm_count=$(printf '%s' "$vms" | grep -c . || true)

  hook_lines=""
  unreadable=0
  for vm in $(printf '%s\n' "$vms" | awk '{print $1}'); do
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

  # tagged: node VMs this provider created. nodes adds adopted ones, which carry no tag: every VM but
  # the provisioner, an untagged VM named *-provisioner.
  read -r tagged nodes provisioners <<EOF
$(printf '%s\n' "$vms" | awk -F '\t' '
    $1 == "" { next }
    $3 != "" && $3 != "None" { tagged++; nodes++; next }
    $1 ~ /-provisioner$/ { provisioners++; next }
    { nodes++ }
    END { print tagged+0, nodes+0, provisioners+0 }')
EOF
  # A provisioner here at the first poll was kept by an earlier failed operation. The provider deletes
  # it before launching its own, so its removal does not end the watch.
  [ -z "$old_provisioner" ] && old_provisioner=$provisioners
  rollback=""
  if [ "$tagged" -lt "$peak_tagged" ]; then
    rollback="node VMs were removed ($nodes of $NODE_COUNT remain)"
  elif [ "$vm_count" -eq 0 ] && [ "$resource_count" -lt "$peak_resources" ]; then
    rollback="resources are being removed from $RG before any VM booted"
  fi
  # Azure can leave a resource out of one listing, so a rollback counts only when 3 polls in a row show it.
  if [ -n "$rollback" ]; then rollback_polls=$((rollback_polls + 1)); else rollback_polls=0; fi
  if [ "$rollback_polls" -ge 3 ]; then
    echo "[hook-watch] $rollback: the operation is rolling back; standing down (the next apply runs this watch again)"
    exit 1
  fi
  if [ "$provisioners" -lt "$peak_provisioners" ]; then
    if [ "$old_provisioner" -gt 0 ]; then
      old_provisioner=0
      peak_provisioners=$provisioners
    elif [ -z "$rollback" ] && [ "$nodes" -ge "$NODE_COUNT" ]; then
      echo "[hook-watch] the provisioner VM was removed while the nodes remain: it finished; standing down"
      exit 0
    fi
  fi
  [ "$resource_count" -gt "$peak_resources" ] && peak_resources=$resource_count
  [ "$tagged" -gt "$peak_tagged" ] && peak_tagged=$tagged
  [ "$provisioners" -gt "$peak_provisioners" ] && peak_provisioners=$provisioners

  # A boot log that keeps failing (a missing right, say) would hide every hook: no reason to wait longer.
  quiet=$QUIET
  [ "$unreadable" -eq 0 ] && for tag in $(printf '%s' "$TAGS" | tr '|' ' '); do
    if ! grep -qxF "[$tag]" "$STATE/seen" 2>/dev/null; then
      quiet=$UNSEEN_QUIET
      break
    fi
  done
  if [ $(($(date +%s) - last_activity)) -ge "$quiet" ]; then
    echo "[hook-watch] nothing changed in $RG for ${quiet}s; standing down"
    exit 0
  fi
  if [ $(($(date +%s) - started)) -ge "$MAX" ]; then
    echo "[hook-watch] provider timeout window (${MAX}s) reached; standing down -- VMs still waiting keep logging to their boot-diagnostics serial logs (tools/hooks/watch-hooks.sh); the next apply runs this watch again"
    exit 1
  fi
  sleep "$POLL"
done
