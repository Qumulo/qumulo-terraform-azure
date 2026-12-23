output "role_definitions" {
  description = "Role key => role definition resource ID. Pass to the least-privilege module's role_definitions."
  value       = { for k, r in azurerm_role_definition.this : k => r.role_definition_resource_id }
}

output "permissions" {
  description = "Role key => the actions and data actions in this set, sorted."
  value       = { for k, r in local.roles : k => { actions = sort(r.actions), data_actions = sort(r.data_actions) } }
}

output "fingerprint" {
  description = "SHA-256 of the sorted permissions. It changes exactly when the rights change, so it can name a versioned set or tell a pipeline that the roles need review."
  value       = sha256(jsonencode({ for k, r in local.roles : k => { actions = sort(r.actions), data_actions = sort(r.data_actions) } }))
}
