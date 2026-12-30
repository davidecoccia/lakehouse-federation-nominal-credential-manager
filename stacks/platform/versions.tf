terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    azuread    = { source = "hashicorp/azuread", version = "~> 3.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
    time       = { source = "hashicorp/time", version = "~> 0.12" }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

provider "azuread" {}

provider "databricks" {
  host = var.databricks_host
}
