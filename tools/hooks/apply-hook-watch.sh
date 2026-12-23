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
# Environment: WATCH_RG, WATCH_SUBSCRIPTION, WATCH_DEPLOYMENT (required); WATCH_TAGS; WATCH_APPCONFIG_SUFFIX (default io);
# WATCH_POLL_SECONDS (default 30), WATCH_QUIET_SECONDS (default 180),
# WATCH_UNSEEN_QUIET_SECONDS (default 600), WATCH_MAX_SECONDS (default 7200).
#
# In a terminal the watch moves to the background and writes straight to the terminal,
# so terraform_data.hook_watch completes at once: Terraform prints "Still creating..."
# every 10 seconds for each resource that is still running, and waits for it. The
# watch then ends when Terraform does, when this operation's provisioner VM has been
# removed, or when it has reported a failure. Ctrl-C does not stop it, so it can say
# that a rollback is running. It is not in the output of a redirected apply.
#
# Without a terminal (CI), or with WATCH_FOREGROUND=1, it runs in the foreground. There
# it exits 1 only when the operation it watched has certainly failed. Terraform then
# records terraform_data.hook_watch as tainted, and the next apply, the retry, runs the
# watch again; the apply itself had already failed. The certain signs are:
#   - the provisioner's status is an error, by the same words the provider looks for,
#     in two reads in a row;
#   - every storage account the operation created is gone, for 3 polls in a row. The
#     provider deletes storage accounts only when the operation failed.
# In every other case it exits 0, so it never fails a deploy that worked. As Terraform
# waits for it there, it also ends when nothing changed for WATCH_QUIET_SECONDS. That is
# WATCH_UNSEEN_QUIET_SECONDS once the operation has created something, until every wired
# hook has logged and the provisioner has reported a status. While the provisioner
# reports a status that is not final, silence does not end the watch.
#
# WATCH_MAX_SECONDS ends it either way.
#
# In a terminal it writes a new value to the file WATCH_NOTE as it starts, so that the next
# apply runs it again unless this one succeeds. With WATCH_SETTLE=1 the script only puts
# WATCH_VALUE back in that file (hooks-watch.tf runs that after a success).

set -u

if [ "${WATCH_SETTLE:-0}" = 1 ]; then
  if [ -n "${WATCH_VALUE:-}" ]; then printf '%s' "$WATCH_VALUE" >"$WATCH_NOTE"; else rm -f "$WATCH_NOTE"; fi
  exit 0
fi

RG="${WATCH_RG:?}"
# Named on every call: az's own default subscription can change while the apply runs.
SUBSCRIPTION="${WATCH_SUBSCRIPTION:?}"
DEPLOYMENT="${WATCH_DEPLOYMENT:?}"
TAGS="${WATCH_TAGS:-}"
SUFFIX="${WATCH_APPCONFIG_SUFFIX:-io}"
POLL="${WATCH_POLL_SECONDS:-30}"
QUIET="${WATCH_QUIET_SECONDS:-180}"
UNSEEN_QUIET="${WATCH_UNSEEN_QUIET_SECONDS:-600}"
[ "$UNSEEN_QUIET" -lt "$QUIET" ] && UNSEEN_QUIET=$QUIET
MAX="${WATCH_MAX_SECONDS:-7200}"

# The background copy's own mark: the Terraform process it belongs to.
TERRAFORM="${WATCH_TERRAFORM_PID:-}"

say() {
  # Nothing may appear in the terminal once Terraform has returned to the prompt.
  [ -n "$TERRAFORM" ] && ! kill -0 "$TERRAFORM" 2>/dev/null && exit 0
  printf '[hook-watch] %s\n' "$1"
}

if ! command -v az >/dev/null 2>&1; then
  say "az CLI not found on this machine; no progress will be shown (tools/hooks/watch-hooks.sh still works from a machine with az)"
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
  uri=$(az vm boot-diagnostics get-boot-log-uris --subscription "$SUBSCRIPTION" -g "$1" -n "$2" \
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
  if grep -q -F 'AuthorizationFailed' "$1" && grep -q -F 'retrieveBootDiagnosticsData' "$1"; then
    echo "the identity running this lacks Microsoft.Compute/virtualMachines/retrieveBootDiagnosticsData/action (tools/least-privilege grants it)"
  elif grep -q -F 'AuthorizationFailed' "$1"; then
    echo "not authorized: $(grep -m1 -o -E "perform action '[^']+'" "$1" || echo AuthorizationFailed)"
  elif grep -q -E "az login|AADSTS|expired" "$1"; then
    echo "az is not logged in or its login expired (run az login)"
  else
    sed -n -E '/^ERROR:/{s/^ERROR: *//;s/(.{1,200}).*/\1/;p;q;}' "$1" | grep . || echo "az failed"
  fi
}

if [ -z "$TERRAFORM" ] && [ "${WATCH_FOREGROUND:-0}" != 1 ] && { : >/dev/tty; } 2>/dev/null; then
  [ -n "${WATCH_NOTE:-}" ] && printf '%s' "$(date +%s)-$$" 2>/dev/null >"$WATCH_NOTE"
  # A background job of a script ignores Ctrl-C. All three streams are redirected, because Terraform
  # waits until nothing holds the ones it gave this script.
  WATCH_TERRAFORM_PID=$PPID bash "$0" >/dev/tty 2>&1 </dev/null &
  exit 0
fi

STATE=$(mktemp -d)
trap 'rm -rf "$STATE"' EXIT

started=$(date +%s)
last_activity=$started
last_fingerprint=""
list_failures=0
# The quiet window in force, kept from the last poll for the polls whose listing fails.
quiet=$QUIET
first=1
new_nodes=0
nodes_gone=0
nodes_fewer=0
accounts=0
accounts_gone=0
created=0          # this operation has created something
current=""         # this operation's provisioner VM, once it exists
current_id=""
gone_polls=0
status=""
status_errors=0
status_ok=0
status_off=0
completed=0

finish() {
  say "$2"
  exit "$1"
}

# failed <reason>: the operation has failed, and the provider rolls back what it can.
failed() {
  [ -n "$TERRAFORM" ] && finish 0 "$1. Terraform is cleaning up, which can take many minutes: let it finish, and do not press Ctrl-C"
  finish 1 "$1; standing down (the next apply runs this watch again)"
}

# idle <seconds>: whether the watch should end because nothing changed for so long. Only when Terraform waits.
idle() { [ -z "$TERRAFORM" ] && [ $(($(date +%s) - last_activity)) -ge "$1" ]; }

# limited <seconds> <command...>: exits 124 (timeout) or 142 (perl) when the time is up.
limited() {
  local seconds=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout "$seconds" "$@"
  elif command -v perl >/dev/null 2>&1; then
    perl -e 'alarm shift; exec @ARGV' "$seconds" "$@"
  else
    "$@"
  fi
}

# list_group <query args...>: a group that does not exist (yet, or any more) is an empty one.
list_group() {
  limited 90 "$@" >"$STATE/list.out" 2>"$STATE/list.err" && return 0
  grep -q 'ResourceGroupNotFound' "$STATE/list.err" && { : >"$STATE/list.out"; return 0; }
  return 1
}

# read_status: prints the provisioner's status when it changed. The store is named after the deployment,
# as the provisioner is, and the provider resets the status before it launches the provisioner.
read_status() {
  [ -n "$current" ] && [ "$status_off" -eq 0 ] || return 0
  local value="" deployment rc
  deployment=$(printf '%s' "${current%-provisioner}" | tr '[:upper:]' '[:lower:]')
  limited 25 az appconfig kv show --subscription "$SUBSCRIPTION" --endpoint "https://$deployment-deployment.azconfig.$SUFFIX" \
    --key last-run-status --auth-mode login --query value -o tsv >"$STATE/status.out" 2>"$STATE/status.err"
  rc=$?
  if [ "$rc" -eq 124 ] || [ "$rc" -eq 142 ]; then
    # Reachable only through a private endpoint, for example: each further read would hang as long.
    status_off=1
    say "the provisioner's status cannot be reached from this machine; following the VMs instead"
    return 0
  fi
  [ "$rc" -eq 0 ] && value=$(cat "$STATE/status.out")
  if [ -z "$value" ]; then
    if [ "$status_ok" -eq 0 ] && [ ! -f "$STATE/status.told" ]; then
      : >"$STATE/status.told"
      say "the provisioner's status is not readable yet (Azure can take about 15 minutes to apply a new role); following the VMs meanwhile"
    fi
    return 0
  fi
  # "Initializing" is the provider's own reset, so it does not show that the provisioner is running.
  case $value in "Initializing "*) : >"$STATE/status.told" ;; *) status_ok=1 ;; esac
  if [ "$value" != "$status" ]; then
    status=$value
    status_errors=0
    last_activity=$(date +%s)
    case $value in
      # Normal for the first minute, but the full text reads like a failure.
      "Waiting for node "*) say "provisioner: ${value%%. *}" ;;
      *) say "provisioner: $value" ;;
    esac
  fi
  completed=0
  case $value in
    "PROVISIONING COMPLETE") completed=1 ;;
    *Aborting* | *ERROR* | *FAILED*) status_errors=$((status_errors + 1)) ;;
  esac
  [ "$status_errors" -ge 2 ] && failed "the provisioner failed"
  return 0
}

say "watching $RG${TAGS:+, and its boot logs for hook lines: $TAGS}"

while :; do
  # A listing that fails (throttling, a token refresh, the network) is not an empty group: skip this poll.
  # A listing that keeps failing is reported once; the quiet and maximum windows still end the watch.
  ok=0
  if list_group az resource list --subscription "$SUBSCRIPTION" -g "$RG" --query '[].[type, name, tags."qumulo-deployment"]' -o tsv; then
    # Provisioning states are left out, because once the cluster runs, its floating-IP
    # reconciler keeps updating NICs, which would look like activity forever.
    sort -u "$STATE/list.out" >"$STATE/resources"
    if list_group az vm list --subscription "$SUBSCRIPTION" -g "$RG" -d --query '[].[name, powerState, tags."qq:node_id", vmId]' -o tsv; then
      sort "$STATE/list.out" >"$STATE/vms"
      ok=1
    fi
  fi
  if [ "$ok" -eq 0 ]; then
    list_failures=$((list_failures + 1))
    [ "$list_failures" -eq 3 ] && say "cannot list $RG: $(az_reason "$STATE/list.err")"
    if idle "$quiet" || [ $(($(date +%s) - started)) -ge "$MAX" ]; then
      finish 0 "could not list $RG; standing down"
    fi
    sleep "$POLL"
    [ -n "$TERRAFORM" ] && ! kill -0 "$TERRAFORM" 2>/dev/null && exit 0
    continue
  fi
  list_failures=0
  if [ "$first" -eq 1 ]; then
    # What was here before this operation: its nodes, and any provisioner a failed operation left.
    first=0
    cp "$STATE/resources" "$STATE/first.resources"
    awk -F '\t' '{ print $4 }' "$STATE/vms" >"$STATE/first.ids"
  fi

  # Everything below looks only at what this operation created. VMs are told apart by ID, because the
  # provider can delete an old provisioner and create the new one under the same name between two polls.
  grep -vxF -f "$STATE/first.resources" "$STATE/resources" >"$STATE/added"
  awk -F '\t' 'NR == FNR { old[$1] = 1; next } $1 != "" && !($4 in old)' "$STATE/first.ids" "$STATE/vms" >"$STATE/new"
  # A new first.ids file can be empty, which awk would mistake for the second file.
  [ -s "$STATE/first.ids" ] || cp "$STATE/vms" "$STATE/new"
  { [ -s "$STATE/added" ] || [ -s "$STATE/new" ]; } && created=1

  nodes=$(awk -F '\t' '$3 != "" && $3 != "None" { n++ } END { print n + 0 }' "$STATE/new")
  if [ "$nodes" -gt "$new_nodes" ]; then
    say "node VMs: $nodes created"
    new_nodes=$nodes
  fi
  if [ "$nodes" -lt "$new_nodes" ]; then nodes_fewer=$((nodes_fewer + 1)); else nodes_fewer=0; fi
  if [ "$nodes" -eq 0 ] && [ "$new_nodes" -gt 0 ]; then nodes_gone=$((nodes_gone + 1)); else nodes_gone=0; fi

  provisioner=$(awk -F '\t' '($3 == "" || $3 == "None") && $1 ~ /-provisioner$/ { print $1 "\t" $4; exit }' "$STATE/new")
  if [ -n "$provisioner" ]; then
    gone_polls=0
    if [ "${provisioner#*$'\t'}" != "$current_id" ]; then
      current=${provisioner%%$'\t'*}
      current_id=${provisioner#*$'\t'}
      status_errors=0
      say "provisioner VM created; it configures the cluster next"
    fi
  elif [ -n "$current" ]; then
    gone_polls=$((gone_polls + 1))
  fi

  # Only accounts tagged for this deployment, whose unique name is its name and 6 random characters: the
  # group can hold other deployments.
  n=$(awk -F '\t' -v name="$DEPLOYMENT" 'tolower($1) == "microsoft.storage/storageaccounts" && index($3, name "-") == 1 &&
    substr($3, length(name) + 2) ~ /^[a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9][a-z0-9]$/ { n++ } END { print n + 0 }' "$STATE/added")
  [ "$n" -gt "$accounts" ] && accounts=$n
  if [ "$n" -eq 0 ] && [ "$accounts" -gt 0 ]; then accounts_gone=$((accounts_gone + 1)); else accounts_gone=0; fi
  [ "$accounts_gone" -ge 3 ] && failed "the storage accounts this operation created are gone: it is rolling back"
  # Likely rather than certain, so it is only worth a message.
  [ -n "$TERRAFORM" ] && [ "$nodes_fewer" -ge 2 ] && failed "the new node VMs are being removed: the operation is probably rolling back"

  hook_lines=""
  unreadable=0
  [ -n "$TAGS" ] && for vm in $(awk -F '\t' '{ print $1 }' "$STATE/new"); do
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
      # Each reason once per VM, so a missing right is reported, not repeated every poll. Not on the
      # first failure: a VM that is being deleted fails one read.
      if [ "$fails" -ge 2 ] && [ "$BOOT_LOG_ERR" != "$(cat "$STATE/$vm.err" 2>/dev/null)" ]; then
        printf '%s' "$BOOT_LOG_ERR" > "$STATE/$vm.err"
        say "cannot read $vm's boot log: $BOOT_LOG_ERR"
      fi
      continue
    fi
    line=$(grep -aoE "\[(${TAGS})\][^[:cntrl:]\\\\]{0,300}" "$STATE/log" | tail -1 || true)
    [ -z "$line" ] && continue
    # Which wired hooks have logged anywhere so far (the quiet window below depends on it).
    grep -aoE "\[(${TAGS})\]" "$STATE/log" | sort -u >> "$STATE/seen"
    hook_lines="$hook_lines$vm=$line"$'\n'
    if [ "$line" != "$(cat "$STATE/$vm.line" 2>/dev/null)" ]; then
      printf '%s' "$line" > "$STATE/$vm.line"
      say "$vm: $line"
    fi
  done

  fingerprint=$({ cat "$STATE/resources" "$STATE/vms"; printf '%s' "$hook_lines"; } | cksum)
  if [ "$fingerprint" != "$last_fingerprint" ]; then
    last_fingerprint=$fingerprint
    last_activity=$(date +%s)
  fi

  read_status

  # Not when the nodes or storage accounts went with it: a rollback can delete the whole group.
  if [ "$nodes_gone" -eq 0 ] && [ "$accounts_gone" -eq 0 ] && [ "$gone_polls" -gt $((1 - completed)) ]; then
    finish 0 "the provisioner VM was removed: it finished"
  fi

  # A status that is not final, from a provisioner whose nodes are still there: silence means nothing yet.
  hold=0
  [ "$status_ok" -eq 1 ] && [ "$completed" -eq 0 ] && [ "$gone_polls" -eq 0 ] && [ "$nodes_gone" -lt 3 ] && hold=1
  quiet=$QUIET
  if [ "$created" -eq 1 ] && [ "$nodes_gone" -lt 3 ]; then
    [ "$status_ok" -eq 0 ] && quiet=$UNSEEN_QUIET
    # A boot log that keeps failing (a missing right, say) would hide every hook: no reason to wait longer.
    [ "$unreadable" -eq 0 ] && [ -n "$TAGS" ] && for tag in $(printf '%s' "$TAGS" | tr '|' ' '); do
      if ! grep -qxF "[$tag]" "$STATE/seen" 2>/dev/null; then
        quiet=$UNSEEN_QUIET
        break
      fi
    done
  fi
  if [ "$hold" -eq 0 ] && idle "$quiet"; then
    finish 0 "nothing changed in $RG for ${quiet}s; standing down"
  fi
  if [ $(($(date +%s) - started)) -ge "$MAX" ]; then
    finish 0 "provider timeout window (${MAX}s) reached; standing down -- VMs still waiting keep logging to their boot-diagnostics serial logs (tools/hooks/watch-hooks.sh)"
  fi

  # Statuses can last only seconds, so they are read more often than the group is listed.
  waited=0
  while [ "$waited" -lt "$POLL" ]; do
    step=$((POLL - waited)); [ "$step" -gt 10 ] && step=10
    sleep "$step"
    waited=$((waited + step))
    [ -n "$TERRAFORM" ] && ! kill -0 "$TERRAFORM" 2>/dev/null && exit 0
    [ "$waited" -lt "$POLL" ] && read_status
  done
done
