#!/usr/bin/env bash
# Export this deployment's provisioner log to a shareable text file.
#
# The provisioner streams its run log (/var/log/cloud-init-output.log) into a
# Log Analytics workspace named "<deployment_unique_name>-logs" in the
# deployment's resource group (30-day retention), custom table
# QumuloProvisioner_CL. This pulls the whole transcript, in order, log lines
# only.
#
# Works on failed/partial deployments too: it never reads the
# deployment_unique_name output (absent when the cluster resource failed) --
# the resource group comes from the resource_group_unique_name output or,
# failing that, from the argument, and the deployment name is recovered from
# the workspace itself.
#
# Prerequisites: az logged in (az login). Run from the deployment repo root
# (./tools/get-provisioner-log.sh) or from anywhere: when the working
# directory holds no Terraform workspace, the script changes to its own
# parent directory. Uses the az "log-analytics" extension (az installs it on
# first use if missing).

set -euo pipefail

if [ ! -d .terraform ] && [ ! -e terraform.tfstate ]; then
  cd "$(dirname "$0")/.."
fi

# The resource group name is the resource_group_name input, used verbatim.
# The output covers the normal case; a failed first apply may have recorded
# no outputs, so accept the name as an argument for that case.
RG=${1:-$(terraform output -raw resource_group_unique_name 2>/dev/null || true)}
if [ -z "$RG" ]; then
  echo "ERROR: no resource group recorded in Terraform outputs (the apply may have failed early)." >&2
  echo "Pass the resource group name (your resource_group_name value): $0 <resource-group>" >&2
  exit 1
fi

WSINFO=$(az monitor log-analytics workspace list -g "$RG" \
  --query "[?ends_with(name, '-logs')] | [0].{name: name, customerId: customerId}" -o json)
WSNAME=$(jq -r '.name // empty' <<<"$WSINFO")
WS=$(jq -r '.customerId // empty' <<<"$WSINFO")
if [ -z "$WS" ]; then
  echo "ERROR: no provisioner log workspace (*-logs) found in resource group $RG." >&2
  echo "The deployment may have failed before log collection was set up, or the workspace was removed." >&2
  exit 1
fi

DUN=${WSNAME%-logs}
OUT="provisioner-log-$DUN.txt"

# JSON, not tsv: a log line can hold tabs, which tsv cannot tell from its column separator.
az monitor log-analytics query -w "$WS" \
  --analytics-query "QumuloProvisioner_CL | sort by TimeGenerated asc | project RawData" \
  -o json | jq -r '.[].RawData' > "$OUT"

echo "Wrote $(wc -l < "$OUT") log lines to $OUT"
