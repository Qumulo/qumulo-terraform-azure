#!/usr/bin/env bash
# Tests of the step lists in ci/presets/: lifecycle.sh accepts every line, and no step has more node
# vCPUs at once than the Azure test keeps free for a run of that preset. Raise the limit there before a
# preset may go over it.
#
# Usage: ci/tests/test-presets.sh
# Needs only bash, coreutils, grep and sed. Exit 0 when every check passes, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
presets="$here/../presets"
# shellcheck disable=SC2016  # the text of the script's own line
grammar=$(sed -n 's/^  \[\[ "$st" =~ \(\^(replace.*)\$\) \]\] \\$/\1/p' "$here/../lifecycle.sh")

pass=0 fail=0 failures=()
check() { # $1 what, $2 want, $3 got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1)); failures+=("$1: want [$2], got [$3]")
  fi
}

peak() { # step lines on stdin: "<most node vCPUs at once> <step it happens in>"
  # The inputs start one node of 8 vCPUs. A new size, other zones and "replace" build every new node
  # before the old ones go; a scale adds nodes to those there are.
  local st now next n size=8 nodes=1 new most=8 at=create
  while IFS= read -r st; do
    now=$((nodes * size)) next=$now
    case "$st" in
      start-nodes=*) nodes=${st#*=}; next=$((nodes * size)) ;;
      vm-type=Standard_L*) new=${st#*Standard_L}; size=${new%%[a-z]*}; next=$((now + nodes * size)) ;;
      zones=* | replace) next=$((now * 2)) ;;
      nodes=*,zones=*) n=${st#nodes=}; nodes=${n%%,*}; next=$((now + nodes * size)) ;;
      nodes=*) n=${st#nodes=}; [ "$n" -le "$nodes" ] || next=$((n * size)); nodes=$n ;;
    esac
    [ "$next" -le "$most" ] || { most=$next; at=$st; }
  done
  echo "$most $at"
}
list() { sed -E 's/#.*//; s/^[[:space:]]+//; s/[[:space:]]+$//; /^$/d' "$presets/$1"; }

# An empty pattern would match every line.
check "the grammar was found" "^(replace|" "${grammar:0:10}"
for preset in basic topology default; do
  # start-nodes and deletion-protection are not in the grammar of the steps: they come first, in this order.
  while IFS= read -r st; do
    check "$preset: $st" 1 "$(grep -cE -- "$grammar" <<<"$st")"
  done < <(list "$preset" | sed -E '1{/^start-nodes=([3-9]|1[0-9]|2[0-4])$/d}' | sed '1{/^deletion-protection$/d}')
done

check "basic starts with 3 nodes" start-nodes=3 "$(list basic | head -n 1)"
check "topology starts with 3 nodes" start-nodes=3 "$(list topology | head -n 1)"
check "basic turns deletion protection on" deletion-protection "$(list basic | sed -n 2p)"
check "topology turns deletion protection on" deletion-protection "$(list topology | sed -n 2p)"
check "default has no step" "" "$(list default)"
check "basic: at most 24 node vCPUs" "24 start-nodes=3" "$(list basic | peak)"
check "topology: at most 48 node vCPUs" "48 zones=1,2,3" "$(list topology | peak)"
check "default: one node" "8 create" "$(list default | peak)"

# The sum itself, on orders that must not be used, and on the list from before start-nodes.
check "a resize of three nodes is too much" "72 vm-type=Standard_L16s_v4" "$(printf '%s\n' start-nodes=3 vm-type=Standard_L16s_v4 | peak)"
check "a replacement of three larger nodes is too much" "96 zones=2" \
  "$(printf '%s\n' vm-type=Standard_L16s_v4 nodes=3 zones=2 | peak)"
check "nodes and zones in one step" "32 nodes=3,zones=1" "$(printf '%s\n' nodes=3,zones=1 | peak)"
check "topology before start-nodes" "48 zones=1,2,3" \
  "$(printf '%s\n' nodes=3 rotate-ssh-key node-tags zones=1,2,3 zones=1 nodes=1 vm-type=Standard_L16s_v4 | peak)"

# What topology is for: a real scale-in, a resize of one node, and a real scale-out.
check "topology: scales in, resizes, scales out" "nodes=1 vm-type=Standard_L16s_v4 nodes=3" "$(list topology | tail -n 3 | paste -sd ' ')"

echo "preset tests: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
  printf '  %s\n' "${failures[@]}"
  exit 1
fi
exit 0
