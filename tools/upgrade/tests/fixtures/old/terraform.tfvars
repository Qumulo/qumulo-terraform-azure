deployment_name                 = "upgtest"
azure_subscription_id           = "11111111-2222-3333-4444-555555555555"
location                        = "westus2"
resource_group_name             = "upg-rg"
subnet_id                       = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/net/providers/Microsoft.Network/virtualNetworks/v/subnets/s"
vm_type                         = "Standard_L16s_v3"
node_count                      = 3
cluster_name                    = "upgtest"
cluster_product_type            = "HOT"
admin_pwd_or_keyvault_secret_id = "Sup3rSecret!pw"
nexus_api_token                 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQR"
nexus_registration_key          = "old-reg-key"
provisioner_custom_image_id     = "/subscriptions/11111111-2222-3333-4444-555555555555/resourceGroups/img/providers/Microsoft.Compute/galleries/g/images/prov"
ssh_public_key_path             = "keys/id.pub"
tags                            = { owner = "storage-team", "cost-center" = "se${1}" }
node_hooks_files                = { pre_run_file = "my-pre.sh" }
