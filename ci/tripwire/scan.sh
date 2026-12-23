#!/usr/bin/env bash
# Refused-call tripwire: scan Terraform logs (TF_LOG_PROVIDER=INFO output and stderr captures) for
# any sign that Azure refused a call, and fail when it did, whatever Terraform's exit code was.
#
# Usage: scan.sh [-p patterns.txt] [-o hits.txt] -m MANIFEST.sha256
#        scan.sh [-p patterns.txt] [-o hits.txt] FILE...
#   -m  lifecycle.sh's manifest: check every file it lists against its digest, then scan the
#       *.tf.log and *.stderr files it lists. Use this for lifecycle runs: a directory glob would
#       also pick up files the code under test dropped there.
#   -p  pattern file (default: azure-patterns.txt beside this script); one fixed string per line
#   -o  where to write the scrubbed hit lines (default: $RUNNER_TEMP/tripwire-hits.txt; one of the
#       two is required). Created fresh with mode 0600. Never upload it from a public repository.
#
# Stdout carries only counts and text shaped like an Azure operation name, so it is safe for a public
# log. Anything else between the quotes is counted under a placeholder, never printed.
# Exit: 0 no hits; 1 at least one hit; 2 usage error, a missing or unreadable file, a digest that
# does not match, a file name the manifest should not hold, every input empty, or an empty pattern
# list. Treat 2 as a failure.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
patterns="$here/azure-patterns.txt"
hits_out="${RUNNER_TEMP:+$RUNNER_TEMP/tripwire-hits.txt}"
manifest=""

usage() { echo "usage: scan.sh [-p patterns.txt] [-o hits.txt] (-m MANIFEST.sha256 | FILE...)" >&2; exit 2; }
while getopts "p:o:m:" opt; do
  case "$opt" in
    p) patterns=$OPTARG ;;
    o) hits_out=$OPTARG ;;
    m) manifest=$OPTARG ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[ -n "$hits_out" ] || { echo "tripwire: set RUNNER_TEMP or pass -o" >&2; exit 2; }

files=()
if [ -n "$manifest" ]; then
  [ "$#" -eq 0 ] || usage
  [ -f "$manifest" ] && [ -r "$manifest" ] || { echo "tripwire: cannot read manifest $manifest" >&2; exit 2; }
  dir=$(cd "$(dirname "$manifest")" && pwd)
  # Every line must be "<sha256>  <plain name>"; anything else means the manifest was tampered with.
  if LC_ALL=C grep -v -q -E '^[0-9a-f]{64}  [a-z0-9][a-z0-9.-]{0,127}$' "$manifest"; then
    echo "tripwire: manifest has a line that is not a digest and a plain log name" >&2; exit 2
  fi
  (cd "$dir" && sha256sum --quiet --strict -c -- "$(basename "$manifest")") >&2 \
    || { echo "tripwire: a log does not match its digest in the manifest" >&2; exit 2; }
  while read -r _ name; do
    case "$name" in *.tf.log|*.stderr) files+=("$dir/$name") ;; esac
  done <"$manifest"
  [ "${#files[@]}" -ge 1 ] || { echo "tripwire: manifest lists no logs" >&2; exit 2; }
else
  [ "$#" -ge 1 ] || usage
  files=("$@")
fi

# A blank pattern would match every line, so strip blanks and comments first.
[ -r "$patterns" ] || { echo "tripwire: cannot read pattern file $patterns" >&2; exit 2; }
pattern_list=$(grep -v -e '^[[:space:]]*$' -e '^[[:space:]]*#' "$patterns" || true)
[ -n "$pattern_list" ] || { echo "tripwire: pattern file $patterns has no patterns" >&2; exit 2; }

nonempty=0
for f in "${files[@]}"; do
  [ -f "$f" ] && [ -r "$f" ] || { echo "tripwire: cannot read $f" >&2; exit 2; }
  [ -s "$f" ] && nonempty=$((nonempty + 1))
done
[ "$nonempty" -gt 0 ] || { echo "tripwire: every input is empty; was logging on?" >&2; exit 2; }

# A fresh private file, whatever was there before.
rm -f -- "$hits_out"
(umask 077; : >"$hits_out")
total=0
for f in "${files[@]}"; do
  # grep exits 1 on no match and 2 on error; only 2 is a failure here.
  set +e
  matches=$(grep -F -n -e "$pattern_list" -- "$f")
  rc=$?
  set -e
  [ "$rc" -le 1 ] || { echo "tripwire: grep failed on $f" >&2; exit 2; }
  [ -n "$matches" ] || continue
  n=$(printf '%s\n' "$matches" | wc -l)
  total=$((total + n))
  # Scrub anything secret-shaped before the lines leave memory. The file name is passed to awk as
  # data, never as part of a sed or awk program.
  printf '%s\n' "$matches" \
    | sed -E -e 's/(sig=)[^&"[:space:]]*/\1REDACTED/g' \
             -e 's/(Bearer )[A-Za-z0-9._~+\/=-]+/\1REDACTED/g' \
             -e 's/("(value|password|secret|token|key)"[[:space:]]*:[[:space:]]*")[^"]*/\1REDACTED/gI' \
    | F=$(basename -- "$f") awk '{ print ENVIRON["F"] ":" $0 }' >>"$hits_out"
done

if [ "$total" -eq 0 ]; then
  echo "tripwire: clean ($nonempty non-empty of ${#files[@]} files scanned)"
  exit 0
fi

echo "tripwire: $total refused-call line(s); Azure operations refused:"
# Only the refused action itself, read from the refusal clause (so a LinkedAuthorizationFailed line
# names the missing action, not the one it had), and only when it looks like an operation name.
# Scopes and resource IDs name customer resources and stay out of a public log.
ops=$(LC_ALL=C grep -o -E "does not have (authorization|permission) to perform action(\(s\))? '[^']*'" "$hits_out" \
  | LC_ALL=C sed -E "s/^[^']*'([^']*)'$/\1/" | tr ',' '\n' \
  | LC_ALL=C sed -E 's/^[[:space:]]+|[[:space:]]+$//g' \
  | LC_ALL=C awk '{ print (length($0) <= 200 && $0 ~ /^[A-Za-z][A-Za-z0-9]*(\.[A-Za-z0-9]+)+(\/[A-Za-z0-9._-]+)+$/) ? $0 : "(text withheld: not an Azure operation name)" }' \
  | sort | uniq -c | sort -rn || true)
if [ -n "$ops" ]; then
  printf '%s\n' "$ops" | sed 's/^/  /'
else
  echo "  (no action named in the matching lines, e.g. a data-plane, Graph or policy refusal; read the hits file)"
fi
echo "tripwire: scrubbed lines in the hits file (do not upload from a public repository)"
exit 1
