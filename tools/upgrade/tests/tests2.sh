#!/usr/bin/env bash
# Tests for the review fixes.
SUITE=tests2; . "$(dirname "$0")/lib.sh"
mkold() { rm -rf $1; cp -r old $1; }
TOKEN=ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQR

# LP the documented way: shared values only in the wrapper's tfvars
mkold a1; L=a1/tools/least-privilege; sed -i 's/^\(deployer_principal_id *= *\).*/\1"99999999-8888-7777-6666-555555555555"/' $L/terraform.tfvars
grep -q '99999999' $L/terraform.tfvars || echo 'deployer_principal_id = "99999999-8888-7777-6666-555555555555"' >> $L/terraform.tfvars
echo '{"version":4,"serial":3,"lineage":"lp","outputs":{},"resources":[]}' > $L/terraform.tfstate
fresh_new b1; U b1 --from a1 >r1 2>&1; rc=$?
[ $rc = 0 ] && [ -f b1/tools/least-privilege/terraform.tfstate ] && grep -q '99999999' b1/tools/least-privilege/terraform.tfvars && [ "$(grep -c -E '^[a-z_]+ *=' b1/tools/least-privilege/terraform.tfvars)" = 1 ] && ok "LP documented usage: only LP's own change written, state carried" || bad "LP documented rc=$rc"

# symlinked auto.tfvars
mkold a2; echo 'node_count = 5' > a2/real-count.txt; ln -s real-count.txt a2/count.auto.tfvars
fresh_new b2; U b2 --from a2 >r2 2>&1; grep -q 'node_count *= 5' b2/terraform.tfvars && ok "symlinked auto.tfvars read" || bad "symlink"

# --var-file, and the warning without it
mkold a3; echo 'vm_type = "Standard_L32s_v3"' > a3/prod.tfvars
fresh_new b3; U b3 --from a3 >r3 2>&1; grep -q "prod.tfvars in .* isn't loaded" r3 && grep -q 'vm_type *= "Standard_L16s_v3"' b3/terraform.tfvars && ok "unloaded prod.tfvars reported" || bad "prod warn"
fresh_new b3b; U b3b --from a3 --var-file a3/prod.tfvars >r3b 2>&1; grep -q 'vm_type *= "Standard_L32s_v3"' b3b/terraform.tfvars && ! grep -q "isn't loaded" r3b && ok "--var-file read" || bad "--var-file"

# required secret only in TF_VAR_
mkold a4; sed -i '/admin_pwd_or_keyvault_secret_id/d' a4/terraform.tfvars
fresh_new b4; TF_VAR_admin_pwd_or_keyvault_secret_id='EnvOnly!pw1' U b4 --from a4 >r4 2>&1; rc=$?
[ $rc = 0 ] && ! grep -q admin_pwd b4/terraform.tfvars && grep -q 'keep  admin_pwd_or_keyvault_secret_id in your environment' r4 && ! grep -q 'EnvOnly' r4 && ok "TF_VAR-only required: used, not written, not printed" || bad "TF_VAR required rc=$rc"
fresh_new b4b; TF_VAR_nexus_api_token=$TOKEN U b4b --from old >r4b 2>&1; grep -q 'TF_VAR_nexus_api_token is set' r4b && ok "renamed TF_VAR warned" || bad "TF_VAR rename warn"

# cloud block: leftover local state not copied
mkold a5; printf 'terraform {\n  cloud {\n    organization = "x"\n    workspaces { name = "w" }\n  }\n}\n' > a5/backend.tf
fresh_new b5; U b5 --from a5 >r5 2>&1; [ ! -e b5/terraform.tfstate ] && grep -q 'backend is configured' r5 && cmp -s a5/backend.tf b5/backend.tf && ok "cloud block: backend carried, stale state not copied" || bad "cloud"

# local backend with its own path
mkold a6; rm a6/terraform.tfstate; mkdir -p a6/state; echo '{"version":4,"serial":9,"lineage":"p","outputs":{},"resources":[]}' > a6/state/prod.tfstate
printf 'terraform {\n  backend "local" {\n    path = "state/prod.tfstate"\n  }\n}\n' > a6/backend.tf
fresh_new b6; U b6 --from a6 >r6 2>&1; cmp -s a6/state/prod.tfstate b6/state/prod.tfstate && ok "local backend path state carried" || bad "local path"

# backend.tf deleted (local state)
mkold a7; rm a7/backend.tf
fresh_new b7; U b7 --from a7 >r7 2>&1; [ ! -e b7/backend.tf ] && [ -f b7/backend.tf.release ] && [ -f b7/terraform.tfstate ] && ok "deleted backend.tf: release placeholder moved aside" || bad "deleted backend"

# backend added to a release file
mkold a8; printf '\nterraform {\n  backend "azurerm" {}\n}\n' >> a8/provider.tf
fresh_new b8; U b8 --from a8 >r8 2>&1; grep -q 'added a backend to the release file provider.tf' r8 && ! grep -q 'backend "azurerm" {}' b8/provider.tf && ok "backend in release file reported, file not overwritten" || bad "release backend"

# --force with existing state: moved aside, not lost
fresh_new b9; echo '{"version":4,"serial":1,"lineage":"new","outputs":{},"resources":[]}' > b9/terraform.tfstate
U b9 --from old >r9 2>&1; rc=$?; [ $rc = 1 ] && grep -q 'already has local state' r9 && ! grep -q 'Written by' b9/terraform.tfvars && ok "state conflict refused before writing" || bad "conflict early rc=$rc"
U b9 --from old --force >r9f 2>&1; ls b9/terraform.tfstate.pre-upgrade-* >/dev/null 2>&1 && cmp -s old/terraform.tfstate b9/terraform.tfstate && ok "--force moves state aside, then copies" || bad "--force state"

# rejection without leaking a secret
mkold a10; sed -i "s/$TOKEN/SHORT-TOKEN-SECRET-123/" a10/terraform.tfvars
fresh_new b10; U b10 --from a10 >r10 2>&1; rc=$?; [ $rc = 2 ] && ! grep -q 'SHORT-TOKEN-SECRET' r10 && ok "rejected secret not printed (rc=2)" || bad "secret leak rc=$rc"

# ../ path that resolves from the new checkout
mkdir -p keys-outside; echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGout x' > keys-outside/id.pub
mkold a12; sed -i 's#ssh_public_key_path *= .*#ssh_public_key_path = "../keys-outside/id.pub"#' a12/terraform.tfvars
fresh_new b12; U b12 --from a12 >r12 2>&1; rc=$?; [ $rc = 0 ] && grep -q 'ssh_public_key_path *= "../keys-outside/id.pub"' b12/terraform.tfvars && ok "../ path checked from the new checkout" || bad "../ path rc=$rc"
# long required variable name, supplied only by TF_VAR_ (wrapped "not set" message)
mkold a13; printf 'variable "a_very_long_variable_name_for_wrapping_terraform_messages_xyz" {\n  type = string\n}\n' >> a13/variables.tf
fresh_new b13; TF_VAR_a_very_long_variable_name_for_wrapping_terraform_messages_xyz=v U b13 --from a13 >r13 2>&1; grep -q 'keep  a_very_long_variable_name_for_wrapping_terraform_messages_xyz in your environment' r13 && ok "long TF_VAR-only name detected" || bad "long name"
# unloaded prod.tfvars warned once
[ "$(grep -c 'prod.tfvars' r3 | head -1)" -le 2 ] && ! grep -q 'prod.tfvars is not part of the release' r3 && ok "prod.tfvars warned once" || bad "double warn"
# legacy persistent-storage replication: reported in the header, never written (provider docs)
. "$T/legacy-lib.sh"
mkleg leg2 v1.3.3; gen_state leg2/terraform.tfstate; gen_ps_state leg2/persistent-storage/terraform.tfstate '{"repl":"LRS"}'
fresh_new b11; U b11 --from leg2 --core-version 7.10.0 >r11 2>&1; rc=$?; [ $rc = 0 ] && ! grep -q '^storage_replication_type' b11/terraform.tfvars && grep -q -F 'legacy: LRS' b11/terraform.tfvars && [ ! -e b11/terraform.tfvars.from-legacy ] && ok "legacy storage replication reported, not written" || bad "legacy ps replication rc=$rc"
echo "== $pass passed, $fail failed"
