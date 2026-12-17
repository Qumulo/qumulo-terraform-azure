#!/usr/bin/env bash
#Fails when a Terraform plan deletes a role assignment before creating its replacement.
#
#Azure can leave a principal without working rights for up to about 25 minutes after one of its
#role assignments is deleted and recreated at the same scope, even though the new assignment
#exists at once. A replaced assignment must therefore be planned create-then-delete
#(lifecycle create_before_destroy), never delete-then-create.
#
#Usage: assignment-replacements.sh PLAN_JSON
#  PLAN_JSON is `terraform show -json <planfile>` output. Run it on any plan that may replace
#  assignments: the least-privilege module's upgrade from the last release, and its move to and
#  from a shared role set (role_definitions).
#Exit 0: no assignment is replaced delete-first. Exit 1: at least one is (listed). Exit 2: usage
#or unreadable plan.

set -euo pipefail

plan=${1:-}
[ -n "$plan" ] && [ -r "$plan" ] || { echo "usage: $0 PLAN_JSON" >&2; exit 2; }
jq -e '.format_version' "$plan" >/dev/null 2>&1 || { echo "$plan: not terraform show -json output" >&2; exit 2; }

bad=$(jq -r '.resource_changes[]?
  | select(.type == "azurerm_role_assignment" and .change.actions == ["delete", "create"])
  | .address' "$plan")
replaced=$(jq '[.resource_changes[]?
  | select(.type == "azurerm_role_assignment" and (.change.actions | contains(["delete", "create"])))]
  | length' "$plan")

if [ -n "$bad" ]; then
  echo "FAILED: role assignments replaced delete-first (add lifecycle create_before_destroy):"
  sed 's/^/  /' <<<"$bad"
  exit 1
fi
echo "ok ($replaced role assignments replaced, all create-first)"
