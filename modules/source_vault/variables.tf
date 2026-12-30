variable "source_name" {
  type = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,30}$", var.source_name))
    error_message = "Source names must match ^[a-z][a-z0-9_]{0,30}$."
  }
}

variable "key_vault_name" { type = string }
variable "resource_group_name" { type = string }
variable "location" { type = string }
variable "tenant_id" { type = string }
variable "log_analytics_workspace_id" { type = string }
variable "secrets_catalog_name" { type = string }
variable "platform_sp_object_id" { type = string }
variable "platform_sp_application_id" { type = string }

variable "deployer_user_name" {
  description = "Admin applying the platform stack: gets CREATE CONNECTION on the credential, nothing else."
  type        = string
}

variable "purge_protection_enabled" {
  type    = bool
  default = true
}

variable "network" {
  description = "Key Vault firewall. Networking (private endpoints, NCC) is a customer prerequisite."
  type = object({
    default_action = string
    ip_rules       = list(string)
  })
  default = { default_action = "Deny", ip_rules = [] }
}
