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

variable "admin_pwd_or_keyvault_secret_id" {
  description = "Provide either a plaintext administrator password or the resource ID of an Azure Key Vault secret, in the form <key_vault_resource_id>/secrets/<secret_name>."
  type        = string
  sensitive   = true
}

variable "nexus_api_token_or_keyvault_secret_id" {
  description = "OPTIONAL: Provide either a plaintext Nexus API token, the resource ID of an Azure Key Vault secret, or a Key Vault secret URI. Null only when the provider gets the token from QUMULO_NEXUS_API_TOKEN; the provider requires a token."
  type        = string
  sensitive   = true
  default     = null
  nullable    = true
}

variable "ssh_public_key_keyvault_secret_id" {
  description = "OPTIONAL: Resource ID or URI of the Azure Key Vault secret that holds the SSH public key for the cluster nodes. Null when the key comes from somewhere else."
  type        = string
  default     = null
  nullable    = true
}
