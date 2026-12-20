#Plan-only tests that hook files with Windows (CRLF) line endings reach the cluster resource with
#LF only: they are inlined into a bash boot script. Every provider is mocked, so no credentials
#or network access are needed. .gitattributes keeps the CRLF fixture as it is.

mock_provider "azurerm" {}

mock_provider "azurerm" {
  alias = "dns"
}

mock_provider "azapi" {}
mock_provider "random" {}
mock_provider "external" {}

mock_provider "qumulo" {}

override_resource {
  target          = qumulo_filesystem_azure.cluster
  override_during = plan
  values = {
    cluster_version = "7.10.1"
    cluster_reference = {
      cluster_name        = "CNQ-TEST"
      cluster_uuid        = "11111111-1111-1111-1111-111111111111"
      endpoint_ips        = ["10.0.1.10"]
      resource_group_name = "rg-qumulo-test"
      subnet_id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-network-rg/providers/Microsoft.Network/virtualNetworks/my-vnet/subnets/my-subnet"
      uses_floating_ips   = true
    }
  }
}

override_data {
  target = data.azurerm_subnet.selected
  values = {
    address_prefixes = ["10.0.1.0/24"]
    service_endpoint = [
      { service = "Microsoft.KeyVault", locations = ["*"] },
      { service = "Microsoft.Storage", locations = ["*"] },
    ]
  }
}

variables {
  admin_pwd_or_keyvault_secret_id = "Plaintext-Test-Passw0rd!"
  azure_subscription_id           = "00000000-0000-0000-0000-000000000000"
  cluster_name                    = "CNQ-TEST"
  cluster_product_type            = "HOT"
  deployment_name                 = "cnq-test-01"
  location                        = "eastus2"
  node_count                      = 3
  resource_group_name             = "rg-qumulo-test"
  subnet_id                       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-network-rg/providers/Microsoft.Network/virtualNetworks/my-vnet/subnets/my-subnet"
  ssh_public_key_id               = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/my-key-rg/providers/Microsoft.Compute/sshPublicKeys/my-key"
  vm_type                         = "Standard_L8s_v4"
}

run "chained_hooks_are_inlined_with_lf" {
  command = plan

  variables {
    node_hooks_files = {
      pre_run_files  = ["../tests/fixtures/crlf-hook.sh", "../tests/fixtures/crlf-hook.sh"]
      post_run_files = ["../tests/fixtures/crlf-hook.sh"]
    }
    provisioner_hooks_files = {
      pre_run_file  = "../tests/fixtures/crlf-hook.sh"
      post_run_file = "../tests/fixtures/crlf-hook.sh"
    }
  }

  assert {
    condition     = strcontains(file("tests/fixtures/crlf-hook.sh"), "\r\n") && qumulo_filesystem_azure.cluster.node_hooks != null
    error_message = "tests/fixtures/crlf-hook.sh must keep its CRLF line endings, or this file tests nothing."
  }

  assert {
    condition = alltrue([
      for content in [
        qumulo_filesystem_azure.cluster.node_hooks.pre_run,
        qumulo_filesystem_azure.cluster.node_hooks.post_run,
        qumulo_filesystem_azure.cluster.provisioner_hooks.pre_run,
        qumulo_filesystem_azure.cluster.provisioner_hooks.post_run,
      ] : !strcontains(content, "\r") && strcontains(content, "crlf_hook_step=1\necho ")
    ])
    error_message = "Every chained hook must be inlined with LF line endings."
  }
}

run "override_files_are_passed_with_lf" {
  command = plan

  variables {
    node_hooks_files        = { override_file = "../tests/fixtures/crlf-hook.sh" }
    provisioner_hooks_files = { override_file = "../tests/fixtures/crlf-hook.sh" }
  }

  assert {
    condition = alltrue([
      for content in [
        qumulo_filesystem_azure.cluster.node_hooks.override,
        qumulo_filesystem_azure.cluster.provisioner_hooks.override,
      ] : !strcontains(content, "\r") && strcontains(content, "crlf_hook_step=1\necho ")
    ])
    error_message = "override_file must be passed with LF line endings."
  }
}
