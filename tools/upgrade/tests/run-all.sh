#!/usr/bin/env bash
# Run the suites named as arguments, or all of them, side by side; print failures and the totals.
# IMPL, RELEASE_TAR, LEGACY_TARS and LEGREPO pass through (see lib.sh and legacy-lib.sh).
cd "$(dirname "$0")" || exit 1
[ $# -gt 0 ] || set -- tests-variables tests tests2 tests-sources tests-legacy tests-inplace
out=$(mktemp -d) || exit 1
trap 'rm -rf "$out"' EXIT
for s in "$@"; do bash "$s.sh" >"$out/$s" 2>&1 & done
wait
rc=0
for s in "$@"; do
  echo "### $s (IMPL=${IMPL:-sh})"
  grep -v '^PASS' "$out/$s"
  grep -q '^FAIL' "$out/$s" && rc=1
  # A suite that stopped early prints no totals.
  grep -q -E '^(== .*passed|SKIP )' "$out/$s" || { echo "FAIL $s did not finish"; rc=1; }
done
exit $rc
