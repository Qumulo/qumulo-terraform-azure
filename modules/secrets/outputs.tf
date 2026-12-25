#MIT License

#Copyright (c) 2026 Qumulo, Inc.

#Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the Software), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:

#The above copyright notice and this permission notice shall be included in all
#copies or substantial portions of the Software.

#THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
#IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
#FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
#AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
#LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
#OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
#SOFTWARE.

output "resolved_password" {
  value       = local.final_password
  sensitive   = true
  description = "The resolved secret value, pulled either from the plaintext variable or the Azure Key Vault secret reference."
}

output "resolved_token" {
  value       = local.final_token
  sensitive   = true
  description = "The resolved Nexus API token, pulled either from the plaintext variable, the Azure Key Vault secret reference, or null if nexus_api_token_or_keyvault_secret_id was not set (the provider then needs QUMULO_NEXUS_API_TOKEN)."
}

output "resolved_ssh_public_key" {
  value       = local.final_ssh_public_key
  description = "The SSH public key read from Azure Key Vault, or null if ssh_public_key_keyvault_secret_id was not set."
}
