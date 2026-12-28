# Sandbox only: the environment the e2e tests deploy into. Customers bring their own workspace and Log Analytics.
terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
  }
}

provider "azurerm" {
  features {
    resource_group {
      prevent_deletion_if_contains_resources = false
    }
  }
  subscription_id = var.subscription_id
}

variable "subscription_id" { type = string }
variable "location" {
  type    = string
  default = "germanywestcentral"
}
variable "name_prefix" {
  description = "Short unique prefix, e.g. ncm-e2e-ab12."
  type        = string
}
variable "user_a" {
  description = "Existing workspace user that plays test user A (usually the operator)."
  type        = string
}
variable "tags" {
  type    = map(string)
  default = {}
}

resource "azurerm_resource_group" "this" {
  name     = "rg-${var.name_prefix}"
  location = var.location
  tags     = var.tags
}

resource "azurerm_log_analytics_workspace" "this" {
  name                = "log-${var.name_prefix}"
  resource_group_name = azurerm_resource_group.this.name
  location            = var.location
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = var.tags
}

resource "azurerm_databricks_workspace" "this" {
  name                        = "dbw-${var.name_prefix}"
  resource_group_name         = azurerm_resource_group.this.name
  location                    = var.location
  sku                         = "premium"
  managed_resource_group_name = "rg-${var.name_prefix}-dbw-managed"
  tags                        = var.tags
}

provider "databricks" {
  host = "https://${azurerm_databricks_workspace.this.workspace_url}"
}

# Stand-in for the Entra group synced to the account: the users stack only reads its members.
resource "databricks_group" "users" {
  display_name = "${var.name_prefix}-users"
}

data "databricks_user" "a" {
  user_name = var.user_a
}

resource "databricks_group_member" "a" {
  group_id  = databricks_group.users.id
  member_id = data.databricks_user.a.id
}

# Test user B is a service principal with an OAuth secret, so the suite runs without a second human account.
resource "databricks_service_principal" "b" {
  display_name          = "${var.name_prefix}-user-b"
  workspace_access      = true
  databricks_sql_access = true
}

resource "databricks_group_member" "b" {
  group_id  = databricks_group.users.id
  member_id = databricks_service_principal.b.id
}

resource "databricks_service_principal_secret" "b" {
  service_principal_id = databricks_service_principal.b.id
}

output "users_group_display_name" { value = databricks_group.users.display_name }
output "user_b_application_id" { value = databricks_service_principal.b.application_id }
output "user_b_secret" {
  value     = databricks_service_principal_secret.b.secret
  sensitive = true
}
output "resource_group_name" { value = azurerm_resource_group.this.name }
output "location" { value = var.location }
output "log_analytics_workspace_id" { value = azurerm_log_analytics_workspace.this.id }
output "databricks_workspace_resource_id" { value = azurerm_databricks_workspace.this.id }
output "databricks_host" { value = "https://${azurerm_databricks_workspace.this.workspace_url}" }
output "databricks_workspace_id" { value = azurerm_databricks_workspace.this.workspace_id }
