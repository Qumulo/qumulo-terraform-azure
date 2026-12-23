#Plan-only tests of the private DNS zones the provider registers (private_link_*_dns_zone_id) and
#the checks around them. Every provider is mocked, so no credentials or network access are needed.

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

run "provider_zones_reach_the_cluster" {
  command = plan

  variables {
    create_keyvault_private_endpoint        = true
    private_link_keyvault_dns_zone_id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
    disable_keyvault_public_network_access  = true
    create_appconfig_private_endpoint       = true
    private_link_appconfig_dns_zone_id      = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.azconfig.io"
    disable_appconfig_public_network_access = true
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.create_keyvault_private_endpoint == true
    error_message = "create_keyvault_private_endpoint must reach the cluster resource unchanged"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.private_link_keyvault_dns_zone_id == var.private_link_keyvault_dns_zone_id
    error_message = "private_link_keyvault_dns_zone_id must reach the cluster resource unchanged"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.disable_keyvault_public_network_access == true
    error_message = "disable_keyvault_public_network_access must reach the cluster resource unchanged"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.create_appconfig_private_endpoint == true
    error_message = "create_appconfig_private_endpoint must reach the cluster resource unchanged"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.private_link_appconfig_dns_zone_id == var.private_link_appconfig_dns_zone_id
    error_message = "private_link_appconfig_dns_zone_id must reach the cluster resource unchanged"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.disable_appconfig_public_network_access == true
    error_message = "disable_appconfig_public_network_access must reach the cluster resource unchanged"
  }

  assert {
    condition     = length(module.private_dns) == 0
    error_message = "the wrapper must not write records when the provider registers the endpoints"
  }
}

run "one_service_only" {
  command = plan

  variables {
    create_keyvault_private_endpoint  = true
    private_link_keyvault_dns_zone_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
  }

  assert {
    condition     = qumulo_filesystem_azure.cluster.private_link_appconfig_dns_zone_id == null
    error_message = "the other service must stay unset"
  }
}

run "keyvault_zone_without_the_endpoint" {
  command = plan

  variables {
    private_link_keyvault_dns_zone_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
  }

  expect_failures = [var.private_link_keyvault_dns_zone_id]
}

run "keyvault_zone_from_both_sides" {
  command = plan

  variables {
    create_keyvault_private_endpoint  = true
    private_link_keyvault_dns_zone_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
    keyvault_private_dns_zone_id      = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
  }

  expect_failures = [var.private_link_keyvault_dns_zone_id]
}

run "keyvault_public_access_off_without_a_zone" {
  command = plan

  variables {
    create_keyvault_private_endpoint       = true
    disable_keyvault_public_network_access = true
  }

  expect_failures = [var.disable_keyvault_public_network_access]
}

run "appconfig_zone_without_the_endpoint" {
  command = plan

  variables {
    private_link_appconfig_dns_zone_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.azconfig.io"
  }

  expect_failures = [var.private_link_appconfig_dns_zone_id]
}

run "appconfig_zone_from_both_sides" {
  command = plan

  variables {
    create_appconfig_private_endpoint  = true
    private_link_appconfig_dns_zone_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.azconfig.io"
    appconfig_private_dns_zone_id      = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.azconfig.io"
  }

  expect_failures = [var.private_link_appconfig_dns_zone_id]
}

run "appconfig_public_access_off_without_a_zone" {
  command = plan

  variables {
    create_appconfig_private_endpoint       = true
    disable_appconfig_public_network_access = true
  }

  expect_failures = [var.disable_appconfig_public_network_access]
}

run "post_deploy_lockdown_needs_the_wrapper_zone" {
  command = plan

  variables {
    create_keyvault_private_endpoint          = true
    private_link_keyvault_dns_zone_id         = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/dns/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net"
    disable_public_network_access_post_deploy = true
  }

  expect_failures = [var.disable_public_network_access_post_deploy]
}
