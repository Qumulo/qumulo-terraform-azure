# Shared helpers for the legacy upgrade tests: synthetic legacy checkouts and states.
# Nothing here comes from a real deployment; every value is invented.
SUB=11111111-2222-3333-4444-555555555555
LEGREPO=${LEGREPO:-$Q/../azure-terraform-cnq}
# The legacy module's source is not public, so a public CI runner has none. Every suite runs its
# legacy cases last, so it ends here.
if [ -z "${LEGACY_TARS:-}" ] && ! git -C "$LEGREPO" rev-parse -q --verify v1.3.3 >/dev/null 2>&1; then
  echo "SKIP the legacy cases of $SUITE: no azure-terraform-cnq source (set LEGREPO or LEGACY_TARS)"
  echo "== $pass passed, $fail failed"
  exit 0
fi

# mkleg <dir> <tag>: a legacy checkout at <tag> with tfvars that pass the legacy validations.
mkleg() {
  local d=$1 tag=$2 f
  rm -rf "$d"; mkdir -p "$d"; if [ -n "${LEGACY_TARS:-}" ]; then tar -x -C "$d" -f "$LEGACY_TARS/$tag.tar"; else git -C "$LEGREPO" archive "$tag" | tar -x -C "$d"; fi
  f=$d/terraform.tfvars
  sed -i -E "s/^deployment_name *=.*/deployment_name = \"legacytest\"/; s/^az_subscription_id *=.*/az_subscription_id = \"$SUB\"/; s/^az_storage_acnt_name *=.*/az_storage_acnt_name = \"legacypkgsa01\"/; s/^q_cluster_admin_password *=.*/q_cluster_admin_password = \"Leg@cyPw1x\"/; s/^az_zone *=.*/az_zone = \"1\"/; s/^q_node_count *=.*/q_node_count = 4/; s/^q_vm_type *=.*/q_vm_type = \"Standard_L8s_v3\"/; s#^admin_ssh_public_key_path *=.*#admin_ssh_public_key_path = \"./keys/admin.pub\"#" "$f"
  mkdir -p "$d/keys"; echo 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeLegacyKeyFileOnDisk legacy@file' >"$d/keys/admin.pub"
  f=$d/persistent-storage/terraform.tfvars
  sed -i -E "s/^deployment_name *=.*/deployment_name = \"legacytest\"/; s/^az_subscription_id *=.*/az_subscription_id = \"$SUB\"/" "$f"
}
# tfv <dir> <var> <hcl value>: set (or add) a compute tfvars line.
tfv() { local f=$1/terraform.tfvars; if grep -q "^$2 *=" "$f"; then sed -i -E "s#^$2 *=.*#$2 = $3#" "$f"; else echo "$2 = $3" >>"$f"; fi; }
psv() { local f=$1/persistent-storage/terraform.tfvars; if grep -q "^$2 *=" "$f"; then sed -i -E "s#^$2 *=.*#$2 = $3#" "$f"; else echo "$2 = $3" >>"$f"; fi; }

# Defaults of the synthetic compute state; gen_state merges a JSON object of overrides over them.
STATE_DEFAULTS='{
  "sub": "11111111-2222-3333-4444-555555555555",
  "dun": "legacytest-q1w2e3", "dun_output": true,
  "rg": "legacytest-q1w2e3", "rgkind": "data",
  "location": "westus2",
  "sizes": ["Standard_L8s_v3","Standard_L8s_v3","Standard_L8s_v3","Standard_L8s_v3"],
  "zones": ["1","1","1","1"],
  "nid_type": "SystemAssigned", "nid_ids": [],
  "subnet": "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/net-rg/providers/Microsoft.Network/virtualNetworks/vnet1/subnets/snet1",
  "ssh_cidrs": ["10.0.0.0/8"], "ssh_prefix": "", "icmp": false,
  "kv": "data", "kv_id": "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/legacytest-ps-rg/providers/Microsoft.KeyVault/vaults/legacytestpskv",
  "pw_secret": true, "pw_name": "password-legacytest-q1w2e3", "pw_value": "StateSecretValue!9",
  "floats": "10.0.0.10,10.0.0.11,10.0.0.12",
  "prov_id": null,
  "appconf_public": "Enabled", "uuid": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
  "rs": {"persistent_storage_resource_group": "legacytest-ps-rg", "persistent_storage_accounts": ["lt1","lt2","lt3","lt4","lt5"]},
  "disk_types": ["Premium_LRS"],
  "ssh_key": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeLegacyKeyFromState legacy@state",
  "prov_vm": null
}'
# gen_state <out> [overrides json]
gen_state() {
  jq -n --argjson d "$STATE_DEFAULTS" --argjson o "${2:-{\}}" '
    ($d + $o) as $c
    | def res($m; $mode; $t; $n; $insts): {mode: $mode, type: $t, name: $n, provider: "provider[\"registry.terraform.io/hashicorp/azurerm\"]", instances: $insts} + (if $m == "" then {} else {module: $m} end);
      def one($attrs): [{schema_version: 0, attributes: $attrs}];
      def keyed($k; $attrs): {index_key: $k, schema_version: 0, attributes: $attrs};
      ("/subscriptions/" + $c.sub + "/resourceGroups/" + $c.rg) as $rgid
    | {version: 4, terraform_version: "1.5.7", serial: 42, lineage: "synthetic-legacy",
       outputs: ((if $c.dun_output then {deployment_unique_name: {value: $c.dun, type: "string"}} else {} end)
                 + (if $c.uuid then {qumulo_cluster_uuid: {value: $c.uuid, type: "string"}} else {} end)),
       resources: ([
         res(""; "managed"; "null_resource"; "name_lock"; one({id: "123", triggers: {deployment_unique_name: $c.dun}})),
         (if $c.rgkind == "data" then res(""; "data"; "azurerm_resource_group"; "cluster"; one({id: $rgid, name: $c.rg, location: $c.location}))
          elif $c.rgkind == "managed_crg" then res(""; "managed"; "azurerm_resource_group"; "cluster_resource_group"; [keyed(0; {id: $rgid, name: $c.rg, location: $c.location})])
          else res(""; "managed"; "azurerm_resource_group"; "cluster"; one({id: $rgid, name: $c.rg, location: $c.location})) end),
         res("module.qcluster"; "managed"; "azurerm_linux_virtual_machine"; "node";
           [range($c.sizes | length) as $i | keyed($i; {
              id: ($rgid + "/providers/Microsoft.Compute/virtualMachines/" + $c.dun + "-node-" + ($i | tostring)),
              name: ($c.dun + "-node-" + ($i | tostring)), location: $c.location, size: $c.sizes[$i], zone: ($c.zones[$i] // ""),
              identity: (if $c.nid_type then [{type: $c.nid_type, identity_ids: $c.nid_ids, principal_id: "p", tenant_id: "t"}] else [] end),
              admin_ssh_key: [{public_key: $c.ssh_key, username: "adminuser"}]})]),
         res("module.qcluster"; "managed"; "azurerm_network_interface"; "node";
           [range($c.sizes | length) as $i | keyed($i; {id: ($rgid + "/providers/Microsoft.Network/networkInterfaces/nic" + ($i | tostring)),
              ip_configuration: [{name: "primary", primary: true, subnet_id: $c.subnet, private_ip_address: ("10.0.0." + (($i + 4) | tostring))}]})]),
         res("module.qcluster"; "managed"; "azurerm_network_security_rule"; "cluster_ingress";
           ([keyed("SSH"; {name: "SSH", source_address_prefixes: $c.ssh_cidrs, source_address_prefix: $c.ssh_prefix, destination_port_range: "22"}),
             keyed("NFS"; {name: "NFS", source_address_prefixes: $c.ssh_cidrs, source_address_prefix: $c.ssh_prefix, destination_port_range: "2049"})]
            + (if $c.icmp then [keyed("ICMP"; {name: "ICMP", source_address_prefixes: $c.ssh_cidrs, source_address_prefix: ""})] else [] end))),
         (if $c.kv == "data" then res(""; "data"; "azurerm_key_vault"; "cluster"; one({id: $c.kv_id, name: ($c.kv_id | split("/") | last)}))
          elif $c.kv == "secrets" then res("module.secrets"; "managed"; "azurerm_key_vault"; "cluster"; one({id: $c.kv_id, name: ($c.kv_id | split("/") | last)}))
          else empty end),
         (if $c.pw_secret then res("module.secrets"; "managed"; "azurerm_key_vault_secret"; "cluster";
            [keyed("password"; {id: "https://kv.vault.azure.net/secrets/x/1", key_vault_id: $c.kv_id, name: $c.pw_name, value: $c.pw_value}),
             keyed("username"; {id: "https://kv.vault.azure.net/secrets/y/1", key_vault_id: $c.kv_id, name: ("username-" + $c.dun), value: "admin"})]) else empty end),
         (if $c.floats != null then res("module.qprovisioner"; "data"; "azurerm_app_configuration_key"; "floating_ips"; one({key: "floating-ips", value: $c.floats})) else empty end),
         (if $c.prov_id != null then res("module.qprovisioner"; "data"; "azurerm_user_assigned_identity"; "identity"; [keyed(0; {id: $c.prov_id, name: ($c.prov_id | split("/") | last)})]) else empty end),
         res("module.qprovisioner"; "managed"; "azurerm_app_configuration"; "deployment_config"; one({id: ($rgid + "/providers/Microsoft.AppConfiguration/configurationStores/ac"), public_network_access: $c.appconf_public})),
         (if $c.prov_vm != null then res("module.qprovisioner"; "managed"; "azurerm_linux_virtual_machine"; "provisioner"; one({name: $c.prov_vm})) else empty end),
         (if $c.rs != null then res(""; "data"; "terraform_remote_state"; "persistent_storage"; one({backend: "local", outputs: {value: $c.rs, type: ["object", {}]}})) else empty end),
         (range($c.sizes | length) as $i | res("module.qcluster.module.disk[" + ($i | tostring) + "]"; "managed"; "azurerm_managed_disk"; "disk";
           [range(2) as $j | keyed($j; {name: ("d" + ($i | tostring) + ($j | tostring)), storage_account_type: $c.disk_types[$i % ($c.disk_types | length)]})]))
       ])}' >"$1"
}

PS_DEFAULTS='{"rg": "legacytest-ps-rg", "soft": 1000, "naccts": 5, "repl": "ZRS", "lock": false, "rgkind": "data", "sub": "11111111-2222-3333-4444-555555555555"}'
# gen_ps_state <out> [overrides json]
gen_ps_state() {
  jq -n --argjson d "$PS_DEFAULTS" --argjson o "${2:-{\}}" '
    ($d + $o) as $c
    | def res($t; $n; $mode; $insts): {mode: $mode, type: $t, name: $n, provider: "provider[\"registry.terraform.io/hashicorp/azurerm\"]", instances: $insts};
      ("/subscriptions/" + $c.sub + "/resourceGroups/" + $c.rg) as $rgid
      | [range($c.naccts) | "lt" + (. + 1 | tostring)] as $accts
    | {version: 4, terraform_version: "1.5.7", serial: 7, lineage: "synthetic-legacy-ps",
       outputs: ({persistent_storage_resource_group: {value: $c.rg, type: "string"}, persistent_storage_accounts: {value: $accts, type: ["list", "string"]}}
                 + (if $c.soft != null then {soft_capacity_limit: {value: $c.soft, type: "number"}} else {} end)),
       resources: [
         res("azurerm_resource_group"; "cnq_storage"; "data"; [{schema_version: 0, attributes: {id: $rgid, name: $c.rg}}]),
         res("azurerm_storage_account"; "cnq_storage"; "managed"; [range($c.naccts) as $i | {index_key: $i, schema_version: 0, attributes: {id: ($rgid + "/providers/Microsoft.Storage/storageAccounts/" + $accts[$i]), name: $accts[$i], account_replication_type: $c.repl}}]),
         res("azurerm_key_vault"; "cluster"; "managed"; [{schema_version: 0, attributes: {id: ($rgid + "/providers/Microsoft.KeyVault/vaults/legacytestpskv"), name: "legacytestpskv"}}]),
         (if $c.lock then res("azurerm_management_lock"; "resource-group-level"; "managed"; [{index_key: 0, schema_version: 0, attributes: {name: "legacytest-ps", scope: $rgid, lock_level: "CanNotDelete"}}]) else empty end)
       ]}' >"$1"
}
