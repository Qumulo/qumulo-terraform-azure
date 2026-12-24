#!/usr/bin/env bash
# Legacy azure-terraform-cnq -> wrapper tests: synthetic legacy checkouts (real tags) and synthetic states.
SUITE=legacy; . "$(dirname "$0")/lib.sh"
. "$T/legacy-lib.sh"
# chk <description> <command...>: one assertion
chk() { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
# val <tfvars> <name>: the right-hand side of name = ... (terraform fmt aligns the '=')
val() { sed -n -E "s/^$2 *= (.*)\$/\1/p" "$1"; }
is() { [ "$(val "$1" "$2")" = "$3" ] || { echo "    $2: expected [$3] got [$(val "$1" "$2")]"; return 1; }; }
absent() { ! grep -q -E "^$2 *=" "$1"; }
has() { grep -q -F -- "$2" "$1" || { echo "    no [$2] in $1"; return 1; }; }
hasnt() { ! grep -q -F -- "$2" "$1" || { echo "    unexpected [$2] in $1"; return 1; }; }
rc_is() { [ "$1" = "$2" ] || { echo "    rc=$1, expected $2"; return 1; }; }
CORE=7.10.0.1
PSRG=legacytest-ps-rg
KV=/subscriptions/$SUB/resourceGroups/$PSRG/providers/Microsoft.KeyVault/vaults/legacytestpskv
NID=/subscriptions/$SUB/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-node-id
PID=/subscriptions/$SUB/resourceGroups/id-rg/providers/Microsoft.ManagedIdentity/userAssignedIdentities/cnq-prov-id
# run1 <name> <tag> <state overrides> [ps overrides|none] -- [extra args]: legacy checkout L<name> with local
# states, new checkout N<name>, output o<name>; sets rc. The caller may edit L<name> between mk and go.
mk() { mkleg L$1 $2; gen_state L$1/terraform.tfstate "${3:-{\}}"; [ "${4:-}" = none ] || gen_ps_state L$1/persistent-storage/terraform.tfstate "${4:-{\}}"; }
go() { local n=$1; shift; fresh_new N$n; U N$n --from L$n --core-version $CORE "$@" >o$n 2>&1; rc=$?; F=N$n/terraform.tfvars; }

# --- state is required ---------------------------------------------------------------------------
mkleg L1 v1.3.3; go 1
chk "no state: refused, names --legacy-state" eval 'rc_is $rc 1 && has o1 "$(flag legacy-state)" && has o1 "no legacy state found"'
chk "no state: nothing written" eval 'hasnt N1/terraform.tfvars "Written by" && [ ! -e N1/terraform.tfvars.release ]'

# --- --legacy-state / --legacy-storage-state flags (state outside the checkout) -------------------
mkleg L2 v1.3.3; mkdir -p st2; gen_state st2/c.json; gen_ps_state st2/p.json '{"soft": 1400, "naccts": 7}'
go 2 --legacy-state st2/c.json --legacy-storage-state st2/p.json
chk "--legacy-state: rc=0, written" eval 'rc_is $rc 0 && has $F "# Written by tools/upgrade/upgrade.sh"'
chk "--legacy-storage-state read (soft 1400)" is $F soft_capacity_limit_tb 1400
chk "release example kept as terraform.tfvars.release" eval '[ -f N2/terraform.tfvars.release ] && hasnt N2/terraform.tfvars.release "Written by" && has N2/terraform.tfvars.release "QUMULO PROVIDER VARIABLES"'
chk "tfvars mode 0600" private $F
chk "written file passes terraform fmt -check" terraform fmt -check $F
chk "header: import ID, legacy UUID" eval 'has $F "Import ID:           $SUB/legacytest-q1w2e3/legacytest-q1w2e3" && has $F "Legacy cluster UUID: aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"'
# The steps are the same text from both scripts, so they are compared whole.
cat >steps2 <<STEPS
  1. In backend.tf, give the checkout an empty state of its own, never the legacy one.
  2. Set the Nexus API token, which every command below needs: nexus_api_token_or_keyvault_secret_id in
     terraform.tfvars, or QUMULO_NEXUS_API_TOKEN in the environment.
  3. terraform init
     If you deploy with tools/least-privilege, apply it now (see "Using identities you already have" in its
     README). The nodes' identity can't change after the import, nor provisioner_identity_id once it is set.
  4. terraform import qumulo_filesystem_azure.cluster "$SUB/legacytest-q1w2e3/legacytest-q1w2e3"
  5. Check the cluster's capacity limit (qq capacity_clamp_get, or GET /v1/capacity/clamp) and set
     soft_capacity_limit_tb to it, in TB (decimal; the cluster may report slightly less than the round
     number). The first apply records your value without comparing it, and the wrapper can never lower it
     later. To raise the limit, change the value in a separate apply after this one.
  6. terraform plan
     A normal first plan updates the cluster in place, destroys nothing, and may add terraform_data
     resources for the hook watch. Many settings go from unset to a value. IP addresses show as "known
     after apply", which by itself does not mean that they change.
     Stop if it destroys anything, or creates or replaces the cluster. Stop too if it changes vm_type,
     node_count, availability_zones or the image: that rebuilds or removes nodes, even though the plan
     calls it an in-place update.
  7. terraform apply

Import turns on local authentication (access keys) in the cluster's App Configuration store if it was off.
The first apply registers the cluster with Nexus if it isn't registered yet, and can start a provisioner VM.
If it does, it first deletes the legacy module's provisioner VM with its disk and network interface, and it
creates a Log Analytics workspace, a data collection endpoint, and a data collection rule for the provisioner's
log. The plan shows neither, and still says 0 to destroy.
The cluster can pause for several seconds near the end of the first apply (about 10 in one test).
Never run terraform destroy in the legacy checkout afterwards: its state still lists this cluster's resources,
so it would delete them, Key Vault included. Once a plan in the new checkout shows no changes, move the legacy
state, and that of persistent-storage/, to an archive outside the legacy checkout.
STEPS
chk "import steps end the run" diff steps2 <(tr -d '\r' <o2 | tail -n "$(wc -l <steps2)")
chk "decided values: networking_mode, deletion_protection" eval 'is $F networking_mode "\"qumulo_managed\"" && is $F deletion_protection false'
chk "storage_replication_type not written, reported in header" eval 'absent $F storage_replication_type && has $F "legacy: ZRS"'
chk "cluster_uuid absent while App Configuration is public" absent $F cluster_uuid
chk "cluster_version from --core-version" is $F cluster_version "\"$CORE\""
chk "core values" eval 'is $F location "\"westus2\"" && is $F azure_subscription_id "\"$SUB\"" && is $F subnet_id "\"/subscriptions/$SUB/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/vnet1/subnets/snet1\"" && is $F key_vault_id "\"$KV\"" && is $F cluster_name "\"cnq-azure\"" && is $F tags "{ my-tag-key = \"my-tag-value\" }"'
chk "no legacy backend.tf: release backend.tf untouched" eval 'cmp -s N2/backend.tf <(release_file backend.tf)'
chk "existing SSH key file kept in place" is $F ssh_public_key_path "\"$(native "$WORK/L2/keys/admin.pub")\""

# --- local terraform.tfstate found by itself ------------------------------------------------------
mk 3 v1.3.3; go 3
chk "local terraform.tfstate auto-found: rc=0" eval 'rc_is $rc 0 && has $F "legacytest-q1w2e3"'
chk "local persistent-storage state auto-found (soft 1000)" is $F soft_capacity_limit_tb 1000
chk "default run: no lock/endpoint/disk warnings" eval 'hasnt o3 "private endpoints" && hasnt o3 "delete lock" && hasnt o3 "mix types"'

# --- state wins over drifted tfvars ---------------------------------------------------------------
mk 4 v1.3.3 '{"sizes":["Standard_L16s_v3","Standard_L16s_v3","Standard_L16s_v3","Standard_L16s_v3","Standard_L16s_v3"],"zones":["1","2","3","1","2"],"ssh_cidrs":["10.1.0.0/16","192.168.10.0/24"]}'
go 4
chk "drift: rc=0" rc_is $rc 0
chk "drift: vm_type from state + warning" eval 'is $F vm_type "\"Standard_L16s_v3\"" && has o4 "q_vm_type Standard_L8s_v3, but the nodes are Standard_L16s_v3; the nodes win"'
chk "drift: node_count from state + warning" eval 'is $F node_count 5 && has o4 "q_node_count 4, but 5 node VMs run; the VMs win"'
chk "drift: allow_cidrs from NSG + warning" eval 'is $F allow_cidrs "[\"10.1.0.0/16\", \"192.168.10.0/24\"]" && has o4 "the NSG wins"'
chk "zones from the VMs (tfvars az_zone 1)" is $F availability_zones '["1", "2", "3"]'

# --- floating IPs -----------------------------------------------------------------------------------
mk 5 v1.3.3 '{"floats":"10.0.0.10,10.0.0.11, 10.0.0.12,10.0.0.13"}'; tfv L5 q_cluster_fqdn '"cnq.example.com"'; go 5
chk "floats: 4 addresses -> 4, cluster_fqdn kept" eval 'rc_is $rc 0 && is $F floating_ip_count 4 && is $F cluster_fqdn "\"cnq.example.com\""'
mk 6 v1.3.3 '{"floats":"10.0.0.10-12"}'; go 6
chk "floats: range a.b.c.10-12 -> 3" eval 'rc_is $rc 0 && is $F floating_ip_count 3'
mk 7 v1.3.3 '{"floats":"10.0.0.10,10.0.0.11"}'; tfv L7 q_cluster_fqdn '"cnq.example.com"'; go 7
chk "floats: 2 addresses -> 0, fqdn dropped, warning" eval 'rc_is $rc 0 && is $F floating_ip_count 0 && absent $F cluster_fqdn && has o7 "the cluster has 2 floating IP(s)" && has o7 "q_cluster_fqdn is left out"'
mk 8 v1.3.3 '{"floats":""}'; go 8
chk "floats: empty -> 0" eval 'rc_is $rc 0 && is $F floating_ip_count 0'
mk 9 v1.3.3 '{"floats":null}'; go 9
chk "floats: no key in state -> 0" eval 'rc_is $rc 0 && is $F floating_ip_count 0'

# --- password -------------------------------------------------------------------------------------
# (N2 has the secret reference)
chk "password: KV secret reference written" is N2/terraform.tfvars admin_pwd_or_keyvault_secret_id "\"$KV/secrets/password-legacytest-q1w2e3\""
chk "password: plaintext and state secret value absent from file and output" eval 'hasnt N2/terraform.tfvars "Leg@cyPw1x" && hasnt N2/terraform.tfvars "StateSecretValue" && hasnt o2 "Leg@cyPw1x" && hasnt o2 "StateSecretValue"'
mk 10 v1.3.3 '{"pw_secret":false}'; go 10
chk "password: plaintext fallback without a secret in state" eval 'rc_is $rc 0 && is $F admin_pwd_or_keyvault_secret_id "\"Leg@cyPw1x\"" && has $F "The plaintext legacy password"'
chk "password: plaintext not printed" hasnt o10 "Leg@cyPw1x"

# --- v1.0.0: Key Vault from module.secrets in the compute RG, managed RG, no soft output ----------
mk 11 v1.0.0 '{"rgkind":"managed_cluster","kv":"secrets","kv_id":"/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/legacytest-q1w2e3/providers/Microsoft.KeyVault/vaults/legacytest-q1w2e3","ssh_cidrs":["10.0.0.0/16"],"rs":{"persistent_storage_resource_group":"legacytest-ps-rg","persistent_storage_accounts":["lt1","lt2","lt3","lt4","lt5"]}}' '{"soft":null}'
go 11
chk "v1.0.0: rc=0" rc_is $rc 0
chk "v1.0.0: key vault from module.secrets (compute RG)" is $F key_vault_id '"/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/legacytest-q1w2e3/providers/Microsoft.KeyVault/vaults/legacytest-q1w2e3"'
chk "v1.0.0: password ref in that vault" is $F admin_pwd_or_keyvault_secret_id '"/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/legacytest-q1w2e3/providers/Microsoft.KeyVault/vaults/legacytest-q1w2e3/secrets/password-legacytest-q1w2e3"'
chk "v1.0.0: managed RG resource read" is $F resource_group_name '"legacytest-q1w2e3"'
chk "v1.0.0: soft from PS tfvars when PS state has no output" is $F soft_capacity_limit_tb 1000
chk "v1.0.0: no allow_cidrs var in legacy -> NSG sources" is $F allow_cidrs '["10.0.0.0/16"]'
chk "v1.0.0: fmt -check" terraform fmt -check $F

# --- v1.1.9 and v1.2.5 --------------------------------------------------------------------------------
mk 12 v1.1.9 '{"rgkind":"managed_crg","rg":"legacytest-q1w2e3"}'; go 12
chk "v1.1.9: rc=0, RG from managed cluster_resource_group" eval 'rc_is $rc 0 && is $F resource_group_name "\"legacytest-q1w2e3\"" && terraform fmt -check $F'
mk 13 v1.2.5; go 13
chk "v1.2.5: rc=0, values" eval 'rc_is $rc 0 && is $F vm_type "\"Standard_L8s_v3\"" && is $F node_count 4 && terraform fmt -check $F'

# --- persistent_storage_resource_group only when it differs ----------------------------------------
chk "PS RG differs -> written" is N3/terraform.tfvars persistent_storage_resource_group "\"$PSRG\""
mk 14 v1.3.3 '{"rs":{"persistent_storage_resource_group":"LEGACYTEST-Q1W2E3","persistent_storage_accounts":["lt1","lt2","lt3","lt4","lt5"]}}' '{"rg":"LEGACYTEST-Q1W2E3"}'; go 14
chk "PS RG equal to cluster RG (case aside) -> not written" eval 'rc_is $rc 0 && absent $F persistent_storage_resource_group'

# --- deployment_name ------------------------------------------------------------------------------
mk 15 v1.3.3; tfv L15 deployment_name '"LegacyTest"'; go 15
chk "uppercase deployment_name lowercased + warning" eval 'rc_is $rc 0 && is $F deployment_name "\"legacytest\"" && has o15 "becomes legacytest"'
mk 16 v1.3.3; tfv L16 deployment_name '"---"'; go 16
chk "deployment_name '---' refused" eval 'rc_is $rc 1 && has o16 "can'"'"'t become a wrapper deployment_name" && hasnt N16/terraform.tfvars "Written by"'

# --- identities -----------------------------------------------------------------------------------
mk 17 v1.3.3 "{\"nid_type\":\"UserAssigned\",\"nid_ids\":[\"$NID\"],\"prov_id\":\"$PID\"}"; go 17
chk "user-assigned nodes + provisioner identity -> both IDs" eval 'rc_is $rc 0 && is $F cluster_node_identity_id "\"$NID\"" && is $F provisioner_identity_id "\"$PID\""'
mk 18 v1.3.3 "{\"nid_type\":\"UserAssigned\",\"nid_ids\":[\"$NID\"]}"; go 18
chk "user-assigned nodes, no provisioner identity -> warning, no provisioner_identity_id" eval 'rc_is $rc 0 && is $F cluster_node_identity_id "\"$NID\"" && absent $F provisioner_identity_id && has o18 "the legacy provisioner had none"'
mk 19 v1.3.3 "{\"prov_id\":\"$PID\"}"; go 19
chk "system nodes + provisioner identity -> not written + warning" eval 'rc_is $rc 0 && absent $F provisioner_identity_id && absent $F cluster_node_identity_id && has o19 "provisioner_identity_id is left out"'

# --- refusals -------------------------------------------------------------------------------------
mk 20 v1.3.3 '{"sizes":["Standard_L8s_v3","Standard_L8s_v3","Standard_L16s_v3","Standard_L8s_v3"]}'; go 20
chk "refused: mixed VM sizes" eval 'rc_is $rc 1 && has o20 "different sizes" && hasnt N20/terraform.tfvars "Written by"'
mk 21 v1.3.3; tfv L21 q_target_node_count 3; go 21
chk "refused: unfinished shrink (v1.3.3 q_target_node_count)" eval 'rc_is $rc 1 && has o21 "unfinished shrink"'
mk 22 v1.1.9; tfv L22 q_cluster_node_count 3; go 22
chk "refused: unfinished shrink (v1.1.9 q_cluster_node_count)" eval 'rc_is $rc 1 && has o22 "unfinished shrink"'
mk 23 v1.3.3; tfv L23 q_target_node_count 5; go 23
chk "q_target_node_count above q_node_count is not a shrink" rc_is $rc 0
mk 24 v1.3.3; tfv L24 az_environment '"german"'; go 24
chk "refused: german environment" eval 'rc_is $rc 1 && has o24 "az_environment german"'
mk 25 v1.3.3; psv L25 az_subscription_id '"99999999-2222-3333-4444-555555555555"'; go 25
chk "refused: persistent storage in another subscription" eval 'rc_is $rc 1 && has o25 "another subscription"'
mk 26 v1.3.3; fresh_new N26; U N26 --from L26 --core-version 7.8.0 >o26 2>&1; rc=$?
chk "refused: Core 7.8.0" eval 'rc_is $rc 1 && has o26 "older than 7.9.2"'
U N26 --from L26 >o26b 2>&1; rc=$?
chk "refused: no --core-version" eval 'rc_is $rc 1 && has o26b "needs $(flag core-version)"'
mk 27 v1.3.3; tfv L27 az_environment '"usgovernment"'; go 27
chk "usgovernment accepted" eval 'rc_is $rc 0 && is $F azure_environment "\"usgovernment\""'

# --- legacy backend never carried -----------------------------------------------------------------
mk 28 v1.3.3; printf 'terraform {\n  backend "azurerm" {\n    key = "legacy-marker-key"\n  }\n}\n' >L28/backend.tf; go 28
chk "remote legacy backend: stale local state refused" eval 'rc_is $rc 1 && has o28 "is not its state"'
cp L28/terraform.tfstate st28.json; go 28 --legacy-state st28.json
chk "legacy backend.tf not copied + warning" eval 'rc_is $rc 0 && hasnt N28/backend.tf "legacy-marker-key" && [ ! -e N28/backend.tf.release ] && has o28 "backend.tf holds the legacy backend"'

# --- rerun guard, --force, --dry-run ----------------------------------------------------------------
U N3 --from L3 --core-version $CORE >o3r 2>&1; rc=$?
chk "rerun guard" eval 'rc_is $rc 1 && has o3r "already written"'
U N3 --from L3 --core-version $CORE --force >o3f 2>&1; rc=$?
chk "--force rewrites, release example kept" eval 'rc_is $rc 0 && has N3/terraform.tfvars "Written by" && hasnt N3/terraform.tfvars.release "Written by"'
mk 29 v1.3.3; rm L29/keys/admin.pub; go 29 --dry-run
chk "--dry-run writes nothing" eval 'rc_is $rc 0 && hasnt $F "Written by" && [ ! -e N29/terraform.tfvars.release ] && [ ! -e N29/legacy-admin-ssh-key.pub ]'

# --- header import ID with a custom RG ---------------------------------------------------------------
mk 30 v1.3.3 '{"rg":"Custom-Cluster-RG","dun":"legacytest-zz9yy8"}'; go 30
chk "header import ID uses the state's unique name and RG" eval 'rc_is $rc 0 && has $F "Import ID:           $SUB/Custom-Cluster-RG/legacytest-zz9yy8" && is $F resource_group_name "\"Custom-Cluster-RG\""'
mk 31 v1.3.3 '{"dun_output":false,"dun":"legacytest-nolock1"}'; go 31
chk "unique name from null_resource.name_lock when the output is missing" eval 'rc_is $rc 0 && has $F "/legacytest-q1w2e3/legacytest-nolock1"'

# --- warnings: private endpoints, locks, disks --------------------------------------------------------
mk 32 v1.3.3; tfv L32 privatelink_appconfig_dns_zone_resource_group_name '"dns-rg"'; go 32
chk "private-endpoint warning" eval 'rc_is $rc 0 && has o32 "the legacy private endpoints"'
mk 33 v1.3.3 '{}' '{"lock":true}'; go 33
chk "PS state lock warning" eval 'rc_is $rc 0 && has o33 "delete lock on the persistent-storage resource group stays"'
mk 34 v1.3.3 '{"rs":{"persistent_storage_resource_group":"legacytest-q1w2e3","persistent_storage_accounts":["lt1","lt2","lt3","lt4","lt5"]}}' '{"rg":"legacytest-q1w2e3","lock":true}'; psv L34 az_lock_rg true; go 34
chk "PS lock on the cluster RG: blocker warning" eval 'rc_is $rc 0 && has o34 "persistent-storage delete lock is on the cluster resource group"'
mk 35 v1.3.3 '{"disk_types":["Premium_LRS","PremiumV2_LRS"]}'; go 35
chk "mixed disk types warning" eval 'rc_is $rc 0 && has o35 "data disks mix types (PremiumV2_LRS, Premium_LRS)"'

# --- soft capacity, account count ----------------------------------------------------------------------
mk 36 v1.3.3 '{}' '{"soft":1200}'; go 36
chk "soft from PS state output over PS tfvars" eval 'rc_is $rc 0 && is $F soft_capacity_limit_tb 1200'
chk "account-count mismatch warning (5 accounts, 1200 TB -> 6)" has o36 "the cluster has 5 storage accounts; the provider expects 6 for 1200 TB"
chk "no account warning when it matches" hasnt o3 "storage accounts; the provider expects"

# --- SSH key ------------------------------------------------------------------------------------------
mk 37 v1.3.3; rm L37/keys/admin.pub; go 37
chk "missing SSH key file: written from state" eval 'rc_is $rc 0 && is $F ssh_public_key_path "\"legacy-admin-ssh-key.pub\"" && grep -q -F "FakeLegacyKeyFromState" N37/legacy-admin-ssh-key.pub && has o37 "isn'"'"'t on this machine"'

# --- cluster_uuid, provisioner VM, ICMP, zones absent ---------------------------------------------------
mk 38 v1.3.3 '{"appconf_public":"Disabled","prov_vm":"legacytest-q1w2e3-provisioner","icmp":true,"zones":["","","",""]}'; go 38
chk "cluster_uuid written when App Configuration is private" eval 'rc_is $rc 0 && is $F cluster_uuid "\"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee\""'
chk "no advice to remove the provisioner VM (the provider does it)" hasnt o38 "legacytest-q1w2e3-provisioner"
chk "ICMP rule -> nsg_allow_ingress_icmp true" is $F nsg_allow_ingress_icmp true
chk "no zones on the VMs -> availability_zones left out" absent $F availability_zones

# --- the new release's validations reject a value: written, rc=2 -----------------------------------------
mk 39 v1.3.3 '{"subnet":"not-a-subnet-id"}'; go 39
chk "rejected value: written, rc=2" eval 'rc_is $rc 2 && has $F "Written by" && has o39 "the new release rejects these values"'


# --- more edges -------------------------------------------------------------------------------------
mk 40 v1.3.3 '{"floats":"10.0.0.10-10.0.0.14"}'; go 40
chk "floats: full range a.b.c.10-a.b.c.14 -> 5" eval 'rc_is $rc 0 && is $F floating_ip_count 5'
mk 41 v1.0.0 '{"rgkind":"managed_cluster","kv":"secrets"}'; tfv L41 deployment_name '"legacydeploy1234"'; go 41
chk "16-char v1.0.0 deployment_name: shortened only with a warning" eval 'rc_is $rc 0 && is $F deployment_name "\"legacydeploy123\"" && has o41 "deployment_name"'
mk 42 v1.3.3 '{"pw_secret":false}'; tfv L42 q_cluster_admin_password '"Aa1!LongLegacyPasswordThatTheWrapperRejectsBecauseItIsLongerThan72Chars1234"'; go 42
chk "rejected plaintext password (over 72): rc=2, not printed" eval 'rc_is $rc 2 && hasnt o42 "LongLegacyPassword"'
mk 43 v1.3.3 '{"rs":null}' none; go 43
chk "no persistent-storage state at all: rc=0, PS RG unknown, soft from PS tfvars" eval 'rc_is $rc 0 && absent $F persistent_storage_resource_group && is $F soft_capacity_limit_tb 1000'
mk 44 v1.3.3; echo '{"not":"a state"}' >st44.json; fresh_new N44; U N44 --from L44 --core-version $CORE --legacy-state st44.json >o44 2>&1; rc=$?
chk "--legacy-state that isn't a state: refused" eval 'rc_is $rc 1 && has o44 "is not a Terraform state file"'
jq '.resources |= map(select(.name != "cluster_ingress"))' L3/terraform.tfstate >st45.json
mk 45 v1.3.3; cp st45.json L45/terraform.tfstate; go 45
chk "no NSG rules in state, tfvars allow_cidrs set: falls back, warnings still printed" eval 'rc_is $rc 0 && is $F allow_cidrs "[\"10.0.0.0/8\"]" && hasnt o45 "jq: error"'
mk 46 v1.3.3 "{\"nid_type\":\"SystemAssigned, UserAssigned\",\"nid_ids\":[\"$NID\"],\"prov_id\":\"$PID\"}"; go 46
chk "SystemAssigned, UserAssigned nodes: the single user-assigned ID + provisioner ID" eval 'rc_is $rc 0 && is $F cluster_node_identity_id "\"$NID\"" && is $F provisioner_identity_id "\"$PID\""'

# --- review regressions ---------------------------------------------------------------------------
mk 90 v1.3.3 '{"floats":null}'; tfv L90 cluster_floating_ips '["10.0.0.10","10.0.0.11","10.0.0.12","10.0.0.13"]'; go 90
chk "floats absent from state: count from tfvars, CHECK + warning" eval 'rc_is $rc 0 && is $F floating_ip_count 4 && has o90 "is from the tfvars" && has $F "CHECK: from the legacy tfvars"'
mk 91 v1.3.3 '{"kv":"none","rs":{"persistent_storage_resource_group":"legacytest-psrg","keyvault_name":"legacytestkv01"}}' none; go 91
chk "Key Vault built from remote-state keyvault_name" eval 'rc_is $rc 0 && has $F "resourceGroups/legacytest-psrg/providers/Microsoft.KeyVault/vaults/legacytestkv01"'
mk 92 v1.3.3 '{"kv":"none","rs":{"persistent_storage_resource_group":"legacytest-psrg"}}' none; go 92
chk "Key Vault nowhere: refused" eval 'rc_is $rc 1 && has o92 "Key Vault isn'"'"'t in" && [ ! -f N92/terraform.tfvars.release ]'
mk 94 v1.3.3; tfv L94 q_boot_drive_size 512; tfv L94 az_lock_rg true
jq '.resources += [{mode: "data", type: "azurerm_storage_account_sas", name: "storage", provider: "p", instances: [{index_key: 0, schema_version: 0, attributes: {start: "2026-01-02T03:04:05Z", expiry: "2026-01-02T04:04:05Z"}}]}]' L94/persistent-storage/terraform.tfstate >st94.json; cp st94.json L94/persistent-storage/terraform.tfstate
go 94
chk "timestamps in the storage state: read" eval 'rc_is $rc 0 && has $F "key_vault_id"'
chk "dropped settings without a warning: listed" eval 'grep -E "^  not carried: .*az_lock_rg.*q_boot_drive_size" o94 >/dev/null && hasnt o94 "persistent-storage/deployment_name"'
if [ "$IMPL" = sh ]; then
  mkdir -p shim; printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s/shim/argv.log"\nexec %s "$@"\n' "$PWD" "$(command -v jq)" >shim/jq; chmod +x shim/jq; rm -f shim/argv.log
  mk 93 v1.3.3; PATH="$PWD/shim:$PATH" go 93
  chk "password never on jq's command line" eval 'rc_is $rc 0 && [ -s shim/argv.log ] && ! grep -q -F "Leg@cyPw1x" shim/argv.log'
else
  # upgrade.ps1 runs no jq (its jq semantics are native PowerShell), so there is no jq command line to check.
  chk "upgrade.ps1 runs no jq" eval '! grep -q -E "(Get-Command|&) +.?jq\\b" "$UPG/upgrade.ps1"'
fi

echo "== $pass passed, $fail failed"
