terraform {
  required_version = ">= 1.8.0, < 2"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.78"
    }
    azapi = {
      source  = "azure/azapi"
      version = "~> 2"
    }
    azuread = {
      version = "3.10.0"
      source  = "hashicorp/azuread"
    }
    local = {
      version = "2.9.1"
      source  = "hashicorp/local"
    }
    random = {
      version = "3.9.1"
      source  = "hashicorp/random"
    }
  }
  backend "azurerm" {
    resource_group_name  = "uq-sb-camastral-tf"
    storage_account_name = "uqsbcamastraltfstate"
    container_name       = "uq-sb-camastral-tfstate"
    key                  = "terraform.tfstate"
    subscription_id      = "5470e3ce-f0b7-465c-a8d8-b9b8cc6e21e3"
    tenant_id            = "1a5e3f89-3f61-44e5-b9b1-2e987c427a02"
  }
}