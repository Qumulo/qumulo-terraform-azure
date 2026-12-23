#!/usr/bin/env bash
#Fails when a Terraform plan deletes a role assignment before creating its replacement.
#
#Azure can leave a principal without working rights for up to about 25 minutes after one of its
#role assignments is deleted and recreated at the same scope, even though the new assignment
#exists at once. A replaced assignment must therefore be planned create-then-delete
#(lifecycle create_before_destroy), never delete-then-create.
#
#Two plan shapes do that:
#  - a replacement at the same address, planned delete-first;
#  - an assignment deleted at one address and created at another (a renamed resource or for_each key
#    without a moved block). Terraform does not order those two, so the delete can come first. It is
#    caught when the deleted and created assignments share a scope and principal (and role, when the
#    plan knows it).
#
#Usage: assignment-replacements.sh PLAN_JSON
#  PLAN_JSON is `terraform show -json <planfile>` output; state JSON is refused. Run it on any plan
#  that may replace assignments: the least-privilege module's upgrade from the last release, and its
#  move to and from a shared role set (role_definitions).
#Stdout masks for_each keys, which can name customer resources.
#Exit 0: no assignment is replaced delete-first. Exit 1: at least one is (listed). Exit 2: usage
#or not a plan.

set -euo pipefail

plan=${1:-}
[ -n "$plan" ] && [ -r "$plan" ] || { echo "usage: $0 PLAN_JSON" >&2; exit 2; }
# Only a plan has planned_values (state has values instead). resource_changes is left out of a
# plan with no changes, so it may be missing but must be a list when present.
jq -e 'type == "object" and has("format_version") and has("planned_values")
  and ((.resource_changes // []) | type == "array")' "$plan" >/dev/null 2>&1 \
  || { echo "$plan: not terraform show -json output of a plan" >&2; exit 2; }

mask='gsub("\\[\"[^\"]*\"\\]"; "[\"…\"]")'

bad=$(jq -r '.resource_changes // [] | .[]
  | select(.type == "azurerm_role_assignment" and .change.actions == ["delete", "create"])
  | .address | '"$mask" "$plan")

moved=$(jq -r '
  def role(v): v.role_definition_id // v.role_definition_name;
  [.resource_changes // [] | .[] | select(.type == "azurerm_role_assignment")] as $ra
  | ($ra | map(select(.change.actions == ["delete"]))) as $deleted
  | ($ra | map(select(.change.actions == ["create"]))) as $created
  | $deleted[] as $d
  | $created[]
  | select(.change.after.scope != null and .change.after.scope == $d.change.before.scope
      and .change.after.principal_id != null and .change.after.principal_id == $d.change.before.principal_id
      and (role(.change.after) == null or role(.change.after) == role($d.change.before)))
  | "\($d.address) -> \(.address)" | '"$mask" "$plan")

replaced=$(jq '[.resource_changes // [] | .[]
  | select(.type == "azurerm_role_assignment" and (.change.actions | contains(["delete", "create"])))]
  | length' "$plan")

rc=0
if [ -n "$bad" ]; then
  echo "FAILED: role assignments replaced delete-first (add lifecycle create_before_destroy):"
  while IFS= read -r l; do printf '  %s\n' "$l"; done <<<"$bad"
  rc=1
fi
if [ -n "$moved" ]; then
  echo "FAILED: role assignments deleted at one address and recreated at another (add a moved block):"
  while IFS= read -r l; do printf '  %s\n' "$l"; done <<<"$moved"
  rc=1
fi
[ "$rc" = 0 ] && echo "ok ($replaced role assignments replaced, all create-first)"
exit "$rc"
