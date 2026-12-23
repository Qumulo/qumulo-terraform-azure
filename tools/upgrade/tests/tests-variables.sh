#!/usr/bin/env bash
# Checks tools/upgrade/variable-changes.json, which the upgrade scripts read:
#   - its entries, applied in order, give exactly today's variables.tf of the root module and of
#     tools/least-privilege (names, types and defaults);
#   - each release listed has its checksums in tools/upgrade/releases;
#   - every legacy variable has a wrapper variable or a reason why it is dropped;
#   - each release's entry matches the release's tag, and each legacy release's its tag in LEGREPO.
# The last check is skipped where those tags aren't there, and with "current" as argument.
# Needs only bash, awk, jq, and for the last check git. ci/terraform-tests.sh runs it with "current".
set -uo pipefail
Q=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
changes="$Q/tools/upgrade/variable-changes.json"
LEGREPO=${LEGREPO:-$Q/../azure-terraform-cnq}
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
pass=0 fail=0
ok() { echo "PASS $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1"; fail=$((fail + 1)); }
jq_failed="jq could not process the file, for example because a list stands where an object belongs; its message is above."

# vars <variables.tf>: {name: {type, default}}, both as the text in the file, without comments and
# with runs of whitespace as one space. A required variable has no default.
vars() {
  awk '
    function code(s,  i, c, q) { q = 0
      for (i = 1; i <= length(s); i++) { c = substr(s, i, 1)
        if (q) { if (c == "\\") i++; else if (c == "\"") q = 0; continue }
        if (c == "\"") q = 1
        else if (c == "#" || substr(s, i, 2) == "//") return substr(s, 1, i - 1)
        else if (index("[{(", c)) depth++
        else if (index("]})", c)) depth-- }
      return s }
    function flush() { if (key != "") { gsub(/[ \t]+/, " ", val); sub(/^ /, "", val); sub(/ $/, "", val); print name "\t" key "\t" val } key = "" }
    { sub(/\r$/, "") }
    /^[ \t]*variable[ \t]+"/ { split($0, p, "\""); name = p[2]; key = ""; inblk = ($0 !~ /}[ \t]*$/); print name; next }
    inblk && /^}/ { flush(); inblk = 0; next }
    inblk && key == "" && /^  (type|default)[ \t]*=/ { key = $1; sub(/=.*/, "", key); val = $0; sub(/^[^=]*=/, "", val); depth = 0; val = code(val); if (depth <= 0) flush(); next }
    inblk && key != "" { val = val " " code($0); if (depth <= 0) flush() }' "$1" \
    | jq -R -n '[inputs | sub("\r$"; "") | split("\t")] | reduce .[] as $l ({}; .[$l[0]] += (if $l[1] then {($l[1]): ($l[2:] | join("\t"))} else {} end))'
}
# both_vars <root variables.tf> <least-privilege variables.tf>
both_vars() { jq -n --argjson a "$(vars "$1")" --argjson b "$(vars "$2")" '{root: $a, "tools/least-privilege": $b}'; }

# after($v): {vars, errors} once the entries up to $v are applied (all of them when it is null).
replay='
  def apply($e; $w):
      reduce (($e.added // {} | keys[]), ($e.renamed // {} | .[])) as $n (.; if .gone | index([$n]) then
        .errors += ["\($w) uses the name \($n) again, which an earlier entry removed or renamed. The upgrade scripts can\u0027t tell the two apart: use another name."] else . end)
    | reduce ($e.removed // {} | keys[]) as $n (.; if .vars[$n] then del(.vars[$n]) | .gone += [$n] else .errors += ["\($w) removes \($n), which was not a variable then."] end)
    | reduce ($e.renamed // {} | to_entries[]) as $n (.; if .vars[$n.key] and (.vars[$n.value] | not) then .vars[$n.value] = .vars[$n.key] | del(.vars[$n.key]) | .gone += [$n.key]
        else .errors += ["\($w) renames \($n.key) to \($n.value), but the old name was not a variable then, or the new one already was."] end)
    | reduce ($e.changed // {} | to_entries[]) as $n (.; if .vars[$n.key] then .vars[$n.key] |= (. + $n.value | with_entries(select(.value != null)))
        else .errors += ["\($w) changes \($n.key), which was not a variable then."] end)
    | reduce ($e.added // {} | to_entries[]) as $n (.; if .vars[$n.key] then .errors += ["\($w) adds \($n.key), which already was a variable."] else .vars[$n.key] = $n.value end);
  def after($v): [.wrapper[].version] as $all | .wrapper[:(if $v then ($all | index($v)) + 1 else null end)] as $es
    | reduce ("root", "tools/least-privilege") as $m ({vars: {}, errors: []};
        reduce $es[] as $r ({vars: {}, gone: [], errors: .errors, done: .vars}; apply($r[$m] // {}; "\"\($r.version)\", \"\($m)\":")) | {vars: (.done + {($m): .vars}), errors});'

# --- today's variables.tf --------------------------------------------------------------------
if ! jq empty "$changes" 2>"$work/err"; then
  bad "variable-changes.json is not valid JSON: $(cat "$work/err")"; echo "== $pass passed, $fail failed"; exit 1
fi
now=$(both_vars "$Q/variables.tf" "$Q/tools/least-privilege/variables.tf")
report=$(jq -r --argjson now "$now" "$replay"'
  def q: tojson;
  after(null) as $have
  | (.wrapper[-1]) as $last
  | $have.errors[],
    (("root", "tools/least-privilege") as $m
      | $have.vars[$m] as $old | $now[$m] as $new | ($last[$m].added // {}) as $added
      | [ (($new | keys) - ($old | keys))[] | "\(.) is not listed. Add to \"added\":\n      \(q): \($new[.] | q)\n    If it replaces an old variable, add to \"renamed\" instead:\n      \"<old name>\": \(q)" ]
        + [ (($old | keys) - ($new | keys))[]
            | if $added[.] then "\(.) is gone from variables.tf. Delete it from \"added\"."
              else "\(.) is gone from variables.tf. Add to \"removed\", for the upgrade scripts to print:\n      \(q): \"<why, and what to use instead>\"\n    If another variable replaces it, add to \"renamed\" instead:\n      \(q): \"<new name>\"" end ]
        + [ ($new | keys[]) as $n | select($old[$n] and $old[$n] != $new[$n])
            | (["type", "default"] | map(select($old[$n][.] != $new[$n][.]))) as $d
            | "\($n): \($d | map("its \(.) is now \($new[$n][.] // "gone"), and was \($old[$n][.] // "not set")") | join("; ")). "
              + (if $added[$n] then "Correct it in \"added\":\n      \($n | q): \($new[$n] | q)"
                 else "Add to \"changed\":\n      \($n | q): \($d | map({(.): $new[$n][.]}) | add | q)" end) ]
      | select(length > 0)
      | "In \"\($m)\" of the " + (if $last.version == "unreleased" then "\"unreleased\" entry" else "new last entry {\"version\": \"unreleased\"}" end) + ":\n  - " + join("\n  - "))
  ' "$changes" | tr -d '\r') || report="$jq_failed"
if [ -z "$report" ]; then ok "the entries give today's variables of both modules"
else
  bad "tools/upgrade/variable-changes.json does not match variables.tf. The upgrade scripts read it, so list the change there."
  echo "$report" | sed 's/^/  /'
fi
stray=$(cd "$Q" && grep -l -E '^[[:space:]]*variable[[:space:]]+"' ./*.tf tools/least-privilege/*.tf | grep -v '/variables\.tf$')
[ -z "$stray" ] && ok "variables are declared only in variables.tf" || bad "declare variables only in variables.tf, the file the upgrade scripts read; found some in: $(echo $stray)"

missing=""
for v in $(jq -r '.wrapper[].version | select(. != "unreleased")' "$changes" | tr -d '\r'); do
  [ -s "$Q/tools/upgrade/releases/$v.sha256" ] || missing="$missing $v"
done
[ -z "$missing" ] && ok "each release has its checksums" || bad "no tools/upgrade/releases/<tag>.sha256 for$missing; ci/README.md says how to write it"

# --- every legacy variable ends somewhere ------------------------------------------------------
report=$(jq -r --argjson now "$now" '
  . as $c | ("root", "persistent-storage") as $m | ([$c.legacy[][$m].added // [] | .[]] | unique) as $names | $c.legacy_to_wrapper[$m] as $to
  | (($names - ($to | keys))[] | "\($m): \(.) has no \"to\" (the wrapper variable) or \"dropped\" (why)"),
    ((($to | keys) - $names)[] | "\($m): \(.) is not in any legacy release"),
    ($to | to_entries[]
      | if (.value.to != null) == (.value.dropped != null) then "\($m): \(.key) needs either \"to\" or \"dropped\""
        elif .value.to and ($now.root[.value.to] | not) then "\($m): \(.key) goes to \(.value.to), which is not a variable of the wrapper"
        elif (.value.dropped // "x") == "" then "\($m): \(.key) has an empty reason" else empty end)' "$changes" | tr -d '\r') || report="$jq_failed"
if [ -z "$report" ]; then ok "every legacy variable has a wrapper variable or a reason"
else bad "legacy_to_wrapper in tools/upgrade/variable-changes.json:"; echo "$report" | sed 's/^/  - /'; fi

if [ "${1-}" = current ]; then echo "== $pass passed, $fail failed"; [ "$fail" = 0 ]; exit; fi

# --- the releases' tags ------------------------------------------------------------------------
# diff_names: what differs between two {module: {name: ...}} objects, in short.
diff_names='("root", "tools/least-privilege", "persistent-storage") as $m | ($a[$m] // {}) as $x | ($b[$m] // {}) as $y
  | (($x | keys) + ($y | keys) | unique[]) | select($x[.] != $y[.]) | "  - \($m): \(.): the entries say \($x[.] | tojson), the tag \($y[.] | tojson)"'
has_tag() { git -C "$1" rev-parse -q --verify "refs/tags/$2" >/dev/null 2>&1; }
# show <repo> <tag> <path> <file>: an absent file gives an empty one.
show() { git -C "$1" show "$2:$3" >"$4" 2>/dev/null || : >"$4"; }
# newer <repo> <first tag>: the release tags from the first on.
newer() { git -C "$1" tag --contains "$2" 2>/dev/null | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true; }

skipped=""
for v in $(jq -r '.wrapper[].version | select(. != "unreleased")' "$changes" | tr -d '\r'); do
  if ! has_tag "$Q" "$v"; then skipped="$skipped $v"; continue; fi
  show "$Q" "$v" variables.tf "$work/r"; show "$Q" "$v" tools/least-privilege/variables.tf "$work/l"
  d=$(jq -n -r --slurpfile c "$changes" --argjson b "$(both_vars "$work/r" "$work/l")" --arg v "$v" "$replay"'($c[0] | after($v).vars) as $a | '"$diff_names" | tr -d '\r') || d="$jq_failed"
  if [ -z "$d" ]; then ok "wrapper $v: the entries give the tag's variables"; else bad "wrapper $v: the entries differ from the tag"; echo "$d"; fi
done
[ -z "$skipped" ] || echo "SKIP wrapper$skipped: no such tag in this clone (git fetch --tags)"
for v in $(newer "$Q" "$(jq -r '.wrapper[0].version' "$changes" | tr -d '\r')"); do
  jq -e --arg v "$v" '[.wrapper[].version] | index($v)' "$changes" >/dev/null \
    || bad "wrapper $v is released but has no entry: rename \"unreleased\" to \"$v\" (or add an entry without changes)"
done

if ! has_tag "$LEGREPO" "$(jq -r '.legacy[-1].version' "$changes" | tr -d '\r')"; then
  echo "SKIP the legacy releases: no azure-terraform-cnq repository with its tags (set LEGREPO)"
else
  names() { grep -o -E '^variable[[:space:]]+"[A-Za-z0-9_]+"' "$1" | cut -d'"' -f2 | jq -R . | jq -s 'map({(.): true}) | add // {}'; }
  for v in $(jq -r '.legacy[].version' "$changes" | tr -d '\r'); do
    show "$LEGREPO" "$v" variables.tf "$work/r"; show "$LEGREPO" "$v" persistent-storage/variables.tf "$work/l"
    d=$(jq -n -r --slurpfile c "$changes" --argjson r "$(names "$work/r")" --argjson l "$(names "$work/l")" --arg v "$v" '
      ([$c[0].legacy[].version] | index($v)) as $i
      | ([("root", "persistent-storage") as $m | {($m): (reduce $c[0].legacy[:$i + 1][] as $e ([]; . - ($e[$m].removed // []) + ($e[$m].added // [])) | map({(.): true}) | add // {})}] | add) as $a
      | {root: $r, "persistent-storage": $l} as $b | '"$diff_names" | tr -d '\r') || d="$jq_failed"
    if [ -z "$d" ]; then ok "legacy $v: the entries give the tag's variables"; else bad "legacy $v: the entries differ from the tag"; echo "$d"; fi
  done
  for v in $(newer "$LEGREPO" "$(jq -r '.legacy[0].version' "$changes" | tr -d '\r')"); do
    jq -e --arg v "$v" '[.legacy[].version] | index($v)' "$changes" >/dev/null || bad "legacy $v has no entry"
  done
fi
echo "== $pass passed, $fail failed"
[ "$fail" = 0 ]
