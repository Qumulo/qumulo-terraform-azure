#!/usr/bin/env bash
# External data program for hooks-watch.tf: how many node VMs the deployment resource
# group holds at plan time. Reads {"resource_group": "..."} on stdin, prints
# {"count": "N"}. A missing group, a missing az CLI, or a logged-out az all
# count as 0 -- the watch then runs and reports the az problem itself.
set -u
rg=$(sed -n 's/.*"resource_group": *"\([^"]*\)".*/\1/p')
count=0
if command -v az >/dev/null 2>&1 && [ -n "$rg" ]; then
  # Every VM but a provisioner kept by a failed operation: an untagged VM named *-provisioner. Only
  # nodes this provider created carry the tag. Counted here, as count-vms.ps1 does.
  if vms=$(az vm list -g "$rg" --query '[].[name, tags."qq:node_id"]' -o tsv 2>/dev/null); then
    count=$(printf '%s\n' "$vms" | awk -F '\t' '$1 != "" && (($2 != "" && $2 != "None") || $1 !~ /-provisioner$/) { n++ } END { print n+0 }')
  fi
fi
printf '{"count": "%s"}\n' "${count:-0}"
