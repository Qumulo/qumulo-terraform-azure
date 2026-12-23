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

#Optional Qumulo NeuralProtect appliance: a single VM in the cluster's VNet and subnet, in its own
#resource group, <cluster_rg>-td by default. The provider logs in to the cluster's REST API on
#TCP 8000 while it creates the appliance, so the machine that runs Terraform must reach it.
#
#allow_cidrs is deliberately not set. It would open every port of the appliance to those ranges, and
#the appliance has a public IP. Without it, only the VirtualNetwork service tag may connect.
resource "qumulo_threat_detection_azure" "neuralprotect" {
  count    = var.np_provision ? 1 : 0
  provider = qumulo

  cluster_admin_password = module.secrets.resolved_password
  cluster_reference      = qumulo_filesystem_azure.cluster.cluster_reference
  deletion_protection    = var.np_deletion_protection
  resource_group_name    = var.np_resource_group_name
  tags                   = var.tags
  td_admin_password      = module.secrets.resolved_password
  vm_type                = var.np_vm_type

  timeouts {
    create = "${tostring(coalesce(var.provider_create_timeout_minutes, var.provider_timeout_minutes))}m"
    delete = "${tostring(coalesce(var.provider_delete_timeout_minutes, var.provider_timeout_minutes))}m"
    update = "${tostring(coalesce(var.provider_update_timeout_minutes, var.provider_timeout_minutes))}m"
  }
}
