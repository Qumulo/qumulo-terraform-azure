#!/usr/bin/env bash
# Watch boot hooks during a deploy, from any terminal.
#
# Hooks write their progress to /dev/console as "[<hook_name>] message", so
# boot diagnostics captures it. Every 30s this prints each VM's newest hook
# line from its boot-diagnostics serial log. Run alongside terraform apply;
# Ctrl-C to stop watching.
#
# Prerequisites: az logged in (az login). Run from the deployment repo root
# (./tools/hooks/watch-hooks.sh) or from anywhere: when the working directory
# holds no Terraform workspace, the script changes to its own parent directory.
#
# Usage: watch-hooks.sh [<resource-group>] [<hook_name>|<hook_name>|...]
#   resource-group  defaults to the resource_group_unique_name output
#   hook names      defaults to every "[...]" line, including the boot
#                   script's own [main] and [install_package] lines

set -euo pipefail

if [ ! -d .terraform ] && [ ! -e terraform.tfstate ]; then
  cd "$(dirname "$0")/../.."
fi

RG=${1:-$(terraform output -raw resource_group_unique_name 2>/dev/null || true)}
TAGS=${2:-[a-z0-9_-]+}
if [ -z "$RG" ]; then
  echo "ERROR: no resource group recorded in Terraform outputs (mid-first-apply)." >&2
  echo "Pass the resource group name (your resource_group_name value): $0 <resource-group>" >&2
  exit 1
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

LOGF=$(mktemp)
ERRF=$(mktemp)
trap 'rm -f "$LOGF" "$ERRF"' EXIT

echo "Watching boot-diagnostics logs in $RG every 30s for [$TAGS] lines (Ctrl-C to stop)"
while :; do
  if ! VMS=$(az vm list -g "$RG" --query '[].name' -o tsv 2>"$ERRF"); then
    echo "$(date +%T) cannot list the VMs in $RG: $(az_reason "$ERRF")"
    sleep 30
    continue
  fi
  if [ -z "$VMS" ]; then
    echo "$(date +%T) no VMs in $RG yet"
  else
    for VM in $VMS; do
      # -o with a bounded, control-character-terminated pattern: early boot
      # logs are one giant ANSI blob with no newlines, and a line-based grep
      # would return the whole blob.
      rc=0
      read_boot_log "$RG" "$VM" "$LOGF" || rc=$?
      if [ "$rc" -eq 2 ]; then
        echo "$(date +%T) $VM: no boot log yet (the VM has just been created)"
        continue
      elif [ "$rc" -ne 0 ]; then
        echo "$(date +%T) $VM: cannot read its boot log: $BOOT_LOG_ERR"
        continue
      fi
      LINE=$(grep -aoE "\[(${TAGS})\][^[:cntrl:]\\\\]{0,300}" "$LOGF" | tail -1 || true)
      echo "$(date +%T) $VM: ${LINE:-no hook lines (not reached, done long ago, or log rolled)}"
    done
  fi
  sleep 30
done
