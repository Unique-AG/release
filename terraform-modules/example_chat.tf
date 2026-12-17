locals {
  base_subnet   = var.base_subnet
  project       = var.project_internal_name
  project_child = var.company_identifier
  environment   = var.stage_alias
  locations = {
    deployment = var.location_deployment
    monitor    = var.location_monitor
    openai     = var.location_openai
  }
  base_domain = var.base_domain
}
module "context" {
  source      = "./modules/context"
  namespace   = var.application_name
  project     = local.project
  environment = local.environment
  rg_app_main = {
    id       = data.azurerm_resource_group.app_main.id
    name     = data.azurerm_resource_group.app_main.name
    location = data.azurerm_resource_group.app_main.location
  }
  rg_app_net = {
    id       = data.azurerm_resource_group.app_net.id
    name     = data.azurerm_resource_group.app_net.name
    location = data.azurerm_resource_group.app_net.location
  }
  rg_app_tf = {
    id       = data.azurerm_resource_group.app_tf.id
    name     = data.azurerm_resource_group.app_tf.name
    location = data.azurerm_resource_group.app_tf.location
  }
  rg_app_sec = {
    id       = data.azurerm_resource_group.app_sec.id
    name     = data.azurerm_resource_group.app_sec.name
    location = data.azurerm_resource_group.app_sec.location
  }
  rg_app_audit = {
    id       = data.azurerm_resource_group.app_audit.id
    name     = data.azurerm_resource_group.app_audit.name
    location = data.azurerm_resource_group.app_audit.location
  }
  tags = merge(
    {
      ManagedBy = "Terraform"
    },
    local.tags
  )
}
module "vnet" {
  source      = "./modules/vnet"
  context     = module.context
  base_subnet = local.base_subnet
  subnets = [
    {
      name = "AppGW"
      size = 28
    },
    {
      name                              = "TykRedis",
      size                              = 28
      private_endpoint_network_policies = "Disabled"
    },
    {
      name = "Postgres"
      size = 28
      delegations = [
        {
          name = "fs"
          service_delegations = [{
            name = "Microsoft.DBforPostgreSQL/flexibleServers"
            actions = [
              "Microsoft.Network/virtualNetworks/subnets/join/action",
            ]
          }]
        }
      ]
      service_endpoints = ["Microsoft.Storage"]
    },
    {
      name = "AzureBastionSubnet"
      size = 26
    },
    {
      name = "Jumpbox"
      size = 28
    },
    {
      name                              = "CognitiveServices",
      size                              = 28
      private_endpoint_network_policies = "Disabled"
    },
    {
      name              = "AksNodes"
      size              = 24
      service_endpoints = ["Microsoft.Storage"]
    },
    {
      name = "AksPods"
      size = 20
      delegations = [
        {
          name = "aks-delegation"
          service_delegations = [{
            actions = [
              "Microsoft.Network/virtualNetworks/subnets/join/action",
            ]
            name = "Microsoft.ContainerService/managedClusters"
          }]
        }
      ]
      service_endpoints = ["Microsoft.Storage"]
    },
  ]
}
module "monitor" {
  source  = "./modules/az-monitor"
  context = module.context
  action_group_list = {
    "default_alert_group" = {
      severity        = "p0"
      email_addresses = var.p0_email_addresses
    },
  }
}
module "cluster" {
  source                          = "./modules/cluster-mk2"
  context                         = module.context
  subnet_nodes                    = module.vnet.subnets["AksNodes"]
  subnet_pods                     = module.vnet.subnets["AksPods"]
  subnet_appgw                    = module.vnet.subnets["AppGW"]
  storage_retention_period_days   = 1865
  keyvault_access_principals      = [module.jumpbox.vm_identity]
  kubernetes_default_node_size    = var.kubernetes_default_node_size
  kubernetes_version              = var.kubernetes_version
  cilium_enabled                  = var.cilium_enabled
  advanced_networking_enabled     = var.advanced_networking_enabled
  kata_node_pool                  = var.kata_node_pool
  image_cleaner_interval_hours    = var.image_cleaner_interval_hours
  auto_scaler_scale_down_unneeded = var.auto_scaler_scale_down_unneeded
  appgw_5xx_alert_threshold       = var.appgw_5xx_alert_threshold
  domain_config = {
    name        = local.base_domain
    sub_domains = ["api", "id", "reflector"]
  }
  azure_prometheus_grafana_monitor = {
    enabled                = true
    azure_monitor_location = local.locations.monitor
    grafana_major_version  = 12
  }
  audit_containers = [
    "node-chat",
    "node-ingestion",
    "node-ingestion-worker",
    "node-ingestion-worker-chat",
    "node-app-repository",
    "node-scope-management",
    "node-theme",
    "configuration-backend",
  ]
  monitor_action_group_ids = {
    p0 = module.monitor.monitor_action_group_ids.default_alert_group
    p1 = module.monitor.monitor_action_group_ids.default_alert_group
    p2 = module.monitor.monitor_action_group_ids.default_alert_group
    p3 = module.monitor.monitor_action_group_ids.default_alert_group
    p4 = module.monitor.monitor_action_group_ids.default_alert_group
  }
  gateway = {
    sku                         = "WAF_v2"
    mode                        = var.waf_mode
    max_request_body_size_in_kb = 2000
    global_config               = var.gateway_global_config
    waf = {
      custom_rules = [
        {
          name     = "AllowScimEndpoint"
          action   = "Allow"
          priority = 98
          match_conditions = [
            {
              match_variables = [{
                variable_name = "RequestUri"
              }]
              operator     = "BeginsWith"
              match_values = ["/scim"]
            }
          ]
        },
        {
          name     = "AllowMemberSyncEndpoint"
          action   = "Allow"
          priority = 97
          match_conditions = [
            {
              match_variables = [{
                variable_name = "RequestUri"
              }]
              operator     = "BeginsWith"
              match_values = ["/membership-sync"]
            }
          ]
        }
      ]
    }
  }
  speech_service_private_dns_zone_virtual_network_link_name = var.speech_service_private_dns_zone_virtual_network_link_name
  speech_service_private_dns_zone_name                      = var.speech_service_private_dns_zone_name
  virtual_network_id                                        = module.vnet.virtual_network_id
}
module "jumpbox" {
  source                     = "./modules/jumpbox"
  name                       = "jumpbox"
  context                    = module.context
  jumpbox_subnet             = module.vnet.subnets["Jumpbox"]
  bastion_subnet             = module.vnet.subnets["AzureBastionSubnet"]
  log_analytics_workspace_id = module.cluster.log_analytics_workspace_id
  cloud_init_scripts_version = "2024-04"
  shutdown_schedule_enabled  = var.shutdown_schedule_enabled
}
module "postgres" {
  source                     = "./modules/postgres"
  name                       = local.project_child
  context                    = module.context
  flex_storage_mb            = 131072
  flex_sku                   = var.flex_sku
  max_connections            = var.max_connections
  virtual_network_id         = module.vnet.virtual_network_id
  delegated_subnet_id        = module.vnet.subnets["Postgres"].id
  keyvault_access_principals = [module.jumpbox.vm_identity]
}
module "workload_identities" {
  source              = "./modules/az-workload-identity"
  context             = module.context
  aks_oidc_issuer_url = module.cluster.aks_oidc_issuer_url
  identities = {
    cert-manager = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "system"
      roles       = ["DNS Zone Contributor"]
    }
    node-chat = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "chat"
      roles       = ["Cognitive Services User"]
    }
    node-ingestion = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "chat"
      roles       = ["Cognitive Services OpenAI User"]
    }
    node-ingestion-worker = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "chat"
      roles       = ["Cognitive Services User" /* Document Intelligence */]
    }
    node-ingestion-worker-chat = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "chat"
      roles       = ["Cognitive Services User" /* Document Intelligence */]
    }
    assistants-core = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "chat"
      roles       = ["Cognitive Services User" /* Document Intelligence, Grounding with Bing (Foundry project) */]
    }
    backend-service-speech = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "chat"
      roles       = ["Cognitive Services User" /* Speech Service */]
    }
    agentic-ingestion = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "chat"
      roles       = ["Cognitive Services User" /* Document Intelligence */]
    }
    assistants-agentic-table = {
      keyvault_id = module.chat.keyvault_id
      namespace   = "chat"
      roles       = ["Cognitive Services User"]
    }
  }
}
module "defender" {
  source             = "./modules/az-defender"
  context            = module.context
  name               = "defender"
  enable_cwp_storage = true
}
module "chat" {
  source                     = "./modules/chat"
  name                       = "chat"
  context                    = module.context
  openai_account_location    = local.locations.openai
  keyvault_access_principals = [module.jumpbox.vm_identity]
  aks_oidc_issuer_url        = module.cluster.aks_oidc_issuer_url
  database_keyvault_id       = module.postgres.database_keyvault_id
  openai_deployments         = var.openai_deployments
  storage_account_cors_rules = [
    {
      allowed_origins    = ["https://${local.base_domain}"]
      allowed_methods    = ["OPTIONS", "PUT", "GET"]
      allowed_headers    = ["*"]
      exposed_headers    = ["*"]
      max_age_in_seconds = 3600
    },
    {
      allowed_origins    = ["https://*.${local.base_domain}"]
      allowed_methods    = ["OPTIONS", "PUT", "GET"]
      allowed_headers    = ["*"]
      exposed_headers    = ["*"]
      max_age_in_seconds = 3600
    },
  ]
  azure_openai_endpoints                           = [module.switzerlandnorth.endpoints]
  azure_document_intelligence_endpoints            = [module.document-ingelligence-switzerlandnorth.endpoint]
  azure_document_intelligence_endpoint_definitions = [module.document-ingelligence-switzerlandnorth.endpoint_definition]
  postgres_server_id                               = module.postgres.server_id
  user_assigned_identity_ids = [
    module.workload_identities.user_assigned_identity_ids["node-chat"],
    module.workload_identities.user_assigned_identity_ids["node-ingestion"]
  ]
  file_share_provisioner_principal_ids = var.kata_node_pool.enabled ? [module.cluster.cluster_identity_principal_id] : []
}
module "automation" {
  source                     = "./modules/automation"
  name                       = "automation"
  context                    = module.context
  keyvault_access_principals = [module.jumpbox.vm_identity]
}
module "tyk" {
  source                     = "./modules/az-redis"
  name                       = "tyk"
  context                    = module.context
  subnet_pods                = module.vnet.subnets["AksPods"]
  subnet_redis               = module.vnet.subnets["TykRedis"]
  keyvault_access_principals = [module.jumpbox.vm_identity]
  virtual_network_id         = module.vnet.virtual_network_id
  monitor_action_group_ids = {
    p0 = module.monitor.monitor_action_group_ids.default_alert_group
  }
}
module "document-ingelligence-switzerlandnorth" {
  source           = "./modules/az-document-intelligence"
  context          = module.context
  account_location = "switzerlandnorth"
  user_assigned_identity_ids = [
    module.workload_identities.user_assigned_identity_ids["node-ingestion-worker"],
    module.workload_identities.user_assigned_identity_ids["assistants-core"],
    module.workload_identities.user_assigned_identity_ids["node-ingestion-worker-chat"],
  ]
}
module "switzerlandnorth" {
  source           = "./modules/az-openai"
  context          = module.context
  account_location = "switzerlandnorth"
  deployments      = var.openai_deployments_switzerlandnorth
  user_assigned_identity_ids = [
    module.workload_identities.user_assigned_identity_ids["node-chat"],
  ]
}
module "speech_service" {
  source              = "github.com/unique-ag/terraform-modules.git//modules/azure-speech-service?ref=dc3cc760393ef366179ed5179d16e3c1547f22f2"
  key_vault_id        = module.chat.keyvault_id
  resource_group_name = module.context.rg_app_main.name
  speech_service_name = "speech-service"
  tags                = module.context.tags
  accounts = {
    "switzerlandnorth-speech" = {
      location                      = "switzerlandnorth"
      account_kind                  = "SpeechServices"
      account_sku_name              = "S0"
      custom_subdomain_name         = var.speech_service_custom_subdomain_name
      public_network_access_enabled = var.speech_service_public_network_access_enabled
      private_endpoint = {
        subnet_id           = module.vnet.subnets["CognitiveServices"].id
        vnet_id             = module.vnet.virtual_network_id
        vnet_location       = module.context.rg_app_net.location
        private_dns_zone_id = module.cluster.speech_service_private_dns_zone_id
      }
    }
  }
}
module "bing_grounded_search" {
  count               = var.grounding_with_bing.enabled ? 1 : 0
  source              = "github.com/unique-ag/terraform-modules.git//modules/azure-bing-grounded-search?ref=dc3cc760393ef366179ed5179d16e3c1547f22f2"
  key_vault_id        = module.chat.keyvault_id
  resource_group_name = module.context.rg_app_main.name
  tags                = module.context.tags
  foundry_account = {
    name                  = "fdry-${module.context.full_name}-001"
    custom_subdomain_name = "fdry-${module.context.full_name}-001"
    location              = coalesce(var.grounding_with_bing.location, local.locations.openai)
    private_endpoint = {
      subnet_id           = module.vnet.subnets["CognitiveServices"].id
      location            = module.context.rg_app_net.location
      private_dns_zone_id = module.cluster.speech_service_private_dns_zone_id
    }
    diagnostic_settings = {
      log_analytics_workspace_id = module.cluster.log_analytics_workspace_id
      log_category_groups        = ["audit"]
      metric_categories          = []
    }
  }
  foundry_projects = {
    "${module.context.full_name}-agents-001" = {
      description  = "Project to setup Grounded Search for Bing."
      display_name = "${module.context.full_name} - Bing Grounded Search"
    }
  }
  deployment = var.grounding_with_bing.deployment
  bing_account = {
    name              = "bgs-${module.context.full_name}-001"
    resource_group_id = module.context.rg_app_main.id
  }
}
output "grounding_with_bing_secret_names" {
  description = "Key Vault secrets (in the chat Key Vault) to reference from chat.assistantsCore.envSecrets in the tenant helmfile values."
  value       = one(module.bing_grounded_search[*].secret_names)
}
module "sharepoint-connector-secrets" {
  source       = "github.com/unique-ag/connectors.git//services/sharepoint-connector/deploy/terraform/azure/sharepoint-connector-secrets?ref=6c0d76429670256d85e34d07e420ac7b3e3dc029"
  key_vault_id = module.automation.keyvault_id
}