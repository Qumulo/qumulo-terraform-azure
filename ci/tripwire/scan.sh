#!/usr/bin/env bash
# Refused-call tripwire: scan Terraform logs (TF_LOG_PROVIDER=INFO output and stderr captures) for
# any sign that Azure refused a call, and fail when it did, whatever Terraform's exit code was.
#
# Usage: scan.sh [-p patterns.txt] [-o hits.txt] FILE...
#   -p  pattern file (default: azure-patterns.txt beside this script); one fixed string per line
#   -o  where to write the scrubbed hit lines (default: $RUNNER_TEMP/tripwire-hits.txt, else
#       ./tripwire-hits.txt); mode 0600. Never upload it from a public repository.
#
# Stdout carries only counts and Azure operation names, so it is safe for a public log.
# Exit: 0 no hits; 1 at least one hit; 2 usage error, a missing or unreadable file, every input
# empty, or an empty pattern list. Treat 2 as a failure.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
patterns="$here/azure-patterns.txt"
hits_out="${RUNNER_TEMP:-.}/tripwire-hits.txt"

usage() { echo "usage: scan.sh [-p patterns.txt] [-o hits.txt] FILE..." >&2; exit 2; }
while getopts "p:o:" opt; do
  case "$opt" in
    p) patterns=$OPTARG ;;
    o) hits_out=$OPTARG ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[ "$#" -ge 1 ] || usage

# A blank pattern would match every line, so strip blanks and comments first.
[ -r "$patterns" ] || { echo "tripwire: cannot read pattern file $patterns" >&2; exit 2; }
pattern_list=$(grep -v -e '^[[:space:]]*$' -e '^[[:space:]]*#' "$patterns" || true)
[ -n "$pattern_list" ] || { echo "tripwire: pattern file $patterns has no patterns" >&2; exit 2; }

nonempty=0
for f in "$@"; do
  [ -f "$f" ] && [ -r "$f" ] || { echo "tripwire: cannot read $f" >&2; exit 2; }
  [ -s "$f" ] && nonempty=$((nonempty + 1))
done
[ "$nonempty" -gt 0 ] || { echo "tripwire: every input is empty; was logging on?" >&2; exit 2; }

umask 077
: > "$hits_out"
total=0
for f in "$@"; do
  # grep exits 1 on no match and 2 on error; only 2 is a failure here.
  set +e
  matches=$(grep -F -n -e "$pattern_list" -- "$f")
  rc=$?
  set -e
  [ "$rc" -le 1 ] || { echo "tripwire: grep failed on $f" >&2; exit 2; }
  [ -n "$matches" ] || continue
  n=$(printf '%s\n' "$matches" | wc -l)
  total=$((total + n))
  # Scrub anything secret-shaped before the lines leave memory.
  printf '%s\n' "$matches" \
    | sed -E -e 's/(sig=)[^&"[:space:]]*/\1REDACTED/g' \
             -e 's/(Bearer )[A-Za-z0-9._~+\/=-]+/\1REDACTED/g' \
             -e 's/("(value|password|secret|token|key)"[[:space:]]*:[[:space:]]*")[^"]*/\1REDACTED/gI' \
    | sed "s|^|$(basename "$f"):|" >> "$hits_out"
done

if [ "$total" -eq 0 ]; then
  echo "tripwire: clean ($nonempty non-empty of $# files scanned)"
  exit 0
fi

echo "tripwire: $total refused-call line(s); Azure operations named:"
# Only the refused action itself: scopes and resource IDs name customer resources and stay out of
# a public log.
ops=$(grep -o -E "perform action '[^']+'" "$hits_out" | sed -E "s/perform action '([^']+)'/\1/" | sort | uniq -c | sort -rn || true)
if [ -n "$ops" ]; then
  printf '%s\n' "$ops" | sed 's/^/  /'
else
  echo "  (no action named in the matching lines; read the hits file)"
fi
echo "tripwire: scrubbed lines in $hits_out (do not upload from a public repository)"
exit 1
