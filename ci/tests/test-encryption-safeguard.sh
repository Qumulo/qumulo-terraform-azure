#!/usr/bin/env bash
# Tests that tools/least-privilege refuses to delete what gives a cluster access to its encryption key.
#
# Each case applies a copy of the module with mocked providers in one terraform test, then plans a change
# on top of that state. prevent_destroy fails the plan itself, which expect_failures cannot catch, so
# this script reads terraform's output instead. The cases run at the same time, each in its own copy.
#
# Usage: ci/tests/test-encryption-safeguard.sh
# Needs bash, coreutils, grep, sed and terraform, and downloads the providers. No Azure access. Exit 0
# when every check passes, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source_dir="$here/../../tools/least-privilege"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CHECKPOINT_DISABLE=1 TF_IN_AUTOMATION=1 TF_INPUT=0

mkdir -p "$work/module/tests"
cp "$source_dir"/*.tf "$source_dir"/*.tf.example "$work/module/" || exit 1
rm -f "$work/module"/*_override.tf
cp -r "$source_dir/modules" "$work/module/" || exit 1
# The mocks and variables of the module's own tests: all that comes before the first run. Values mocked
# at plan time are made again in the apply, which terraform refuses, so mock them in the apply only.
sed -e '/^run "/,$d' -e '/override_during/d' "$source_dir/tests/role_definitions.tftest.hcl" >"$work/head.hcl"
if ! terraform -chdir="$work/module" init -backend=false -no-color >"$work/init.log" 2>&1; then
  cat "$work/init.log"; echo "FAIL  terraform init"; exit 1
fi

vaults=/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-keys-rg/providers/Microsoft.KeyVault/vaults
key="key_vault_key_id = \"$vaults/my-vault/keys/my-key\""
# Terraform stops at the first two, because the grants are made from them. The case grants lifts the
# guard of those two only, to show that the grants have their own.
made=('azurerm_user_assigned_identity.storage_encryption[0]' 'azapi_resource.disk_encryption_set[0]')
grants=(
  'azurerm_role_assignment.storage_encryption_key[0]'
  'azurerm_role_assignment.disk_encryption_set_key["Key Vault Crypto Service Encryption User"]'
  'azurerm_role_assignment.disk_encryption_set_key["Reader"]'
)

# start CASE VARIABLES [all|made]: applies the module with a key, then plans it with VARIABLES. The third
# argument lifts the guard with the example file: all of it, or only its blocks for the two in made.
start() {
  local dir="$work/$1"
  cp -r "$work/module" "$dir"
  case "${3-}" in
    all) cp "$dir/allow_encryption_destroy.tf.example" "$dir/allow_encryption_destroy_override.tf" ;;
    made) sed '/^resource "azurerm_role_assignment"/,/^}/d' "$dir/allow_encryption_destroy.tf.example" >"$dir/allow_encryption_destroy_override.tf" ;;
  esac
  {
    cat "$work/head.hcl"
    printf 'run "create" {\n  command = apply\n  variables {\n    %s\n  }\n}\n' "$key"
    printf 'run "change" {\n  command = plan\n  variables {\n    %s\n  }\n}\n' "$2"
  } >"$dir/tests/case.tftest.hcl"
  terraform -chdir="$dir" test -no-color >"$work/$1.out" 2>&1 &
}

start same "$key"
start letter-case "key_vault_key_id = \"$vaults/MY-VAULT/keys/my-key\""
start tags "$key"$'\n    tags = { a = "b" }'
start removed 'key_vault_key_id = null'
start adopted "$key"$'\n    adopted_encryption = true'
start grants 'key_vault_key_id = null' made
start override 'key_vault_key_id = null' all
wait

pass=0 fail=0
check() { # check CASE STATUS NAME
  if [ "$2" = 0 ]; then pass=$((pass + 1)); echo "ok    $3"
  else fail=$((fail + 1)); echo "FAIL  $3"; sed 's/^/        /' "$work/$1.out"; fi
}
created() { grep -q 'run "create"\.\.\. pass' "$work/$1.out"; }
allowed() { created "$1" && grep -q 'run "change"\.\.\. pass' "$work/$1.out"; }
refused() { # refused CASE ADDRESS...: the plan fails, and names each address
  local case=$1 a text; shift
  created "$case" && grep -q 'run "change"\.\.\. fail' "$work/$case.out" || return 1
  text=$(tr -s ' \n' ' ' <"$work/$case.out") # terraform wraps its messages
  for a in "$@"; do
    [[ "$text" == *"Resource $a has lifecycle.prevent_destroy set"* ]] || return 1
  done
}

allowed same; check same $? "the same settings again are allowed"
allowed letter-case; check letter-case $? "another letter case in the key ID is allowed"
allowed tags; check tags $? "a tag change is allowed"
refused removed "${made[@]}"; check removed $? "removing key_vault_key_id is refused"
refused adopted "${made[@]}"; check adopted $? "turning on adopted_encryption is refused"
refused grants "${grants[@]}"; check grants $? "deleting only the grants on the vault is refused"
allowed override; check override $? "with the override file, removing the key is allowed"

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
