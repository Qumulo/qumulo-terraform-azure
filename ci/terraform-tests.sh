#!/usr/bin/env bash
# Runs terraform init, validate and test for the root module and for tools/least-privilege, with
# the terraform on the PATH. It also checks that tools/upgrade/variable-changes.json lists every change
# to their variables. No Azure access and no credentials: the tests mock every provider.
# .github/workflows/terraform-tests.yml runs it on several Terraform versions.
#
#   ci/terraform-tests.sh            run the checks; exit 1 if any module fails
#   ci/terraform-tests.sh --minimum  print the lowest Terraform version the modules allow
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
modules=(. tools/least-privilege tools/least-privilege/role-definitions)

minimum() { # the X.Y.Z of required_version = ">= X.Y.Z", which must be the same in every module
  local m v all=''
  for m in "${modules[@]}"; do
    v=$(sed -nE 's/^[[:space:]]*required_version[[:space:]]*=[[:space:]]*">= ([0-9]+\.[0-9]+\.[0-9]+)"[[:space:]]*$/\1/p' "$m/versions.tf")
    [[ "$v" =~ ^[0-9.]+$ ]] || { echo "$m/versions.tf: no single required_version of the form \">= X.Y.Z\"" >&2; return 1; }
    all+="$v"$'\n'
  done
  all=$(printf '%s' "$all" | sort -u)
  [ "$(wc -l <<<"$all")" = 1 ] || { echo "the modules require different Terraform versions: ${all//$'\n'/, }" >&2; return 1; }
  printf '%s\n' "$all"
}

case "${1-}" in
  --minimum) minimum; exit ;;
  '') ;;
  *) echo "usage: $0 [--minimum]" >&2; exit 2 ;;
esac

minimum >/dev/null
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CHECKPOINT_DISABLE=1 TF_IN_AUTOMATION=1 TF_INPUT=0
export TF_PLUGIN_CACHE_DIR="${TF_PLUGIN_CACHE_DIR:-$work/plugins}"
mkdir -p "$TF_PLUGIN_CACHE_DIR"
version=$(terraform version) # not piped into head: with pipefail that can end the script
echo "${version%%$'\n'*}"
failed=()
echo "== tools/upgrade/variable-changes.json"
tools/upgrade/tests/tests-variables.sh current || failed+=("tools/upgrade/variable-changes.json")
for m in "${modules[@]}"; do
  echo "== $m"
  export TF_DATA_DIR="$work/data-${m//\//_}"
  if ! { terraform -chdir="$m" init -backend=false -no-color >"$work/init.log" 2>&1 \
      || terraform -chdir="$m" init -backend=false -no-color >"$work/init.log" 2>&1; }; then # once more: a download can fail
    cat "$work/init.log"; failed+=("$m: init"); continue
  fi
  terraform -chdir="$m" validate -no-color || { failed+=("$m: validate"); continue; }
  terraform -chdir="$m" test -no-color || failed+=("$m: test")
done
if [ "${#failed[@]}" -gt 0 ]; then
  printf 'FAILED %s\n' "${failed[@]}"
  exit 1
fi
echo "all checks passed"
