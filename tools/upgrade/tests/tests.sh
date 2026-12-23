#!/usr/bin/env bash
# Upgrade-script test suite: fresh release archives each time.
SUITE=tests; . "$(dirname "$0")/lib.sh"

fresh_new n1; U n1 --from old >o1 2>&1; rc=$?
[ $rc = 0 ] && ok "basic v1.4.3 rc=0" || bad "basic rc=$rc"
grep -q 'Done. Next, in' o1 && ! grep -q 'terraform import' o1 && ok "no import steps for a wrapper release" || bad "closing message"
grep -q '^nexus_api_token_or_keyvault_secret_id' n1/terraform.tfvars && ok "nexus renamed" || bad "nexus renamed"
! grep -q -E '^(nexus_registration_key|provisioner_custom_image_id|nexus_api_token) ' n1/terraform.tfvars && ok "removed vars absent" || bad "removed vars present"
grep -q 'floating_ip_count *= 5' n1/terraform.tfvars && grep -q 'availability_zones *= \["1", "2", "3"\]' n1/terraform.tfvars && ok "auto.tfvars folded in" || bad "auto.tfvars"
! grep -q SHOULD n1/terraform.tfvars && ok "TF_VAR ignored" || bad "TF_VAR leaked"
private n1/terraform.tfvars && ok "tfvars 0600" || bad "mode"
cmp -s old/backend.tf n1/backend.tf && [ -f n1/backend.tf.release ] && ok "backend.tf carried, release kept" || bad "backend"
[ -f n1/terraform.tfstate ] && [ -f n1/keys/id.pub ] && [ -f n1/hooks/my-pre.sh ] && ok "state + referenced files copied" || bad "copies"
grep -q 'edited the release file outputs.tf' o1 && grep -q 'my_extra.tf is not part' o1 && ok "edited/added files reported" || bad "reports"

# Git for Windows checks the release out with CRLF line endings.
rm -rf oldcr; cp -r old oldcr; for f in oldcr/*.tf; do tr -d '\r' <"$f" | sed 's/$/\r/' >"$f.new" && mv "$f.new" "$f"; done
fresh_new ncr; U ncr --from oldcr >ocr 2>&1
grep -q 'old release: v1.4.3' ocr && grep -q 'edited the release file outputs.tf' ocr && [ "$(grep -c 'edited the release file' ocr)" = "$(grep -c 'edited the release file' o1)" ] && ok "CRLF checkout: release known, only real edits reported" || bad "CRLF checkout"

fresh_new n2; U n2 --from n1 >o2 2>&1; rc=$?
[ $rc = 0 ] && diff <(grep -v '^#' n1/terraform.tfvars) <(grep -v '^#' n2/terraform.tfvars) >/dev/null && ok "round trip identical" || bad "round trip rc=$rc"

U n1 --from old >o3 2>&1; [ $? = 1 ] && grep -q 'already written' o3 && ok "rerun guard" || bad "rerun guard"
U n1 --from old --force >o3f 2>&1; [ $? = 0 ] && ok "--force rewrites" || bad "--force"

rm -rf old5; cp -r old old5; sed -i "/provisioner_custom_image_id/d" old5/terraform.tfvars; printf 'custom_image_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/img/providers/Microsoft.Compute/images/node"\nprovisioner_marketplace_image = [{ publisher = "p", offer = "o", sku = "s", version = "latest" }]\n' > old5/zzz.auto.tfvars
fresh_new n5; U n5 --from old5 >o5 2>&1; rc=$?
[ $rc = 2 ] && grep -q 'rejects these values' o5 && [ -f n5/terraform.tfvars ] && grep -q "$(printf '%s' '# Written by')" n5/terraform.tfvars && ok "new-release rejection: written, rc=2" || bad "rejection rc=$rc"

fresh_new n6; U n6 --from old --dry-run >o6 2>&1; rc=$?
[ $rc = 0 ] && ! grep -q 'Written by' n6/terraform.tfvars && [ ! -e n6/terraform.tfstate ] && ok "dry run writes nothing" || bad "dry run"

# least-privilege with local state and a changed tfvars
rm -rf old7; cp -r old old7; L=old7/tools/least-privilege
printf 'azure_subscription_id = "11111111-2222-3333-4444-555555555555"\nlocation = "westus2"\nresource_group_name = "upg-rg"\nsubnet_id = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/s"\nprovisioner_custom_image_id = "/subscriptions/x/img"\n' > $L/terraform.tfvars
echo '{"version":4,"serial":3,"lineage":"lp","outputs":{},"resources":[]}' > $L/terraform.tfstate
fresh_new n7; U n7 --from old7 >o7 2>&1; rc=$?
[ $rc = 0 ] && [ -f n7/tools/least-privilege/terraform.tfstate ] && grep -q 'Written by' n7/tools/least-privilege/terraform.tfvars && ! grep -q provisioner_custom_image_id n7/tools/least-privilege/terraform.tfvars && ok "least-privilege carried (state, tfvars, removal)" || bad "least-privilege rc=$rc"

# legacy (synthetic legacy state; the legacy path needs one)
. "$T/legacy-lib.sh"
mkleg leg v1.3.3
sed -i 's/^az_zone .*/az_zone = "1,2,3"/; s/^cluster_floating_ips = .*/cluster_floating_ips = ["10.0.0.10","10.0.0.11","10.0.0.12"]/' leg/terraform.tfvars
gen_state leg/terraform.tfstate '{"zones":["1","2","3","1"],"floats":"10.0.0.10,10.0.0.11,10.0.0.12"}'
gen_ps_state leg/persistent-storage/terraform.tfstate
fresh_new n8; U n8 --from leg --core-version 7.8.0 >o8 2>&1; [ $? = 1 ] && grep -q 'older than 7.9.2' o8 && ok "legacy old Core refused" || bad "legacy old core"
U n8 --from leg >o8b 2>&1; [ $? = 1 ] && grep -q -F -- "needs $(flag core-version)" o8b && ok "legacy needs --core-version" || bad "legacy needs core"
U n8 --from leg --core-version 7.10.0.1 >o8c 2>&1; rc=$?
F=n8/terraform.tfvars
[ $rc = 0 ] && grep -q -F 'Written by' $F && [ -f n8/terraform.tfvars.release ] && [ ! -e n8/terraform.tfvars.from-legacy ] && grep -q -F "Import ID:           $SUB/legacytest-q1w2e3/legacytest-q1w2e3" $F && ok "legacy: terraform.tfvars written, release example kept, import ID in header" || bad "legacy rc=$rc"
grep -q 'availability_zones *= \["1", "2", "3"\]' $F && grep -q 'floating_ip_count *= 3' $F && grep -q 'node_count *= 4' $F && grep -q 'subnet_id *= "/subscriptions/1111' $F && grep -q 'vm_type *= "Standard_L8s_v3"' $F && ok "legacy values mapped" || bad "legacy values"
rm -rf leg-nostate; cp -r leg leg-nostate; rm leg-nostate/terraform.tfstate
fresh_new n8n; U n8n --from leg-nostate --core-version 7.10.0.1 >o8n 2>&1; [ $? = 1 ] && grep -q -F -- "$(flag legacy-state)" o8n && ok "legacy without state refused" || bad "legacy no state"
echo "== $pass passed, $fail failed"
