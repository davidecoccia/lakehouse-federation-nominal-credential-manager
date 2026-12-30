terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    random  = { source = "hashicorp/random", version = "~> 3.7" }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

variable "subscription_id" { type = string }
variable "resource_group_name" { type = string }
variable "location" { type = string }
variable "server_name" { type = string }
# CIDR the operator machine egresses from (a /32 for a single IP, wider for a NAT pool).
variable "operator_cidr" { type = string }
variable "serverless_cidrs" { type = list(string) }

resource "random_password" "admin" {
  length  = 32
  special = false
}

resource "azurerm_postgresql_flexible_server" "this" {
  name                          = var.server_name
  resource_group_name           = var.resource_group_name
  location                      = var.location
  version                       = "16"
  sku_name                      = "B_Standard_B1ms"
  storage_mb                    = 32768
  administrator_login           = "e2eadmin"
  administrator_password        = random_password.admin.result
  public_network_access_enabled = true
  zone                          = "1"

  lifecycle {
    ignore_changes = [tags] # subscription policies often add tags
  }
}

# Sandbox only: Databricks serverless reaches the server over its public endpoint. Pass the region's serverless
# outbound prefixes from https://www.databricks.com/networking/v1/ip-ranges.json (type = outbound).
resource "azurerm_postgresql_flexible_server_firewall_rule" "serverless" {
  for_each         = toset(var.serverless_cidrs)
  name             = "serverless-${replace(replace(each.value, ".", "-"), "/", "_")}"
  server_id        = azurerm_postgresql_flexible_server.this.id
  start_ip_address = cidrhost(each.value, 0)
  end_ip_address   = cidrhost(each.value, -1)
}

resource "azurerm_postgresql_flexible_server_firewall_rule" "operator" {
  name             = "operator"
  server_id        = azurerm_postgresql_flexible_server.this.id
  start_ip_address = cidrhost(var.operator_cidr, 0)
  end_ip_address   = cidrhost(var.operator_cidr, -1)
}
