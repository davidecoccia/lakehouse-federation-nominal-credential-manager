variable "subscription_id" { type = string }
variable "resource_group_name" { type = string }
variable "location" { type = string }
variable "name_prefix" {
  description = "Globally-unique prefix, e.g. ncm-contoso."
  type        = string
}
variable "databricks_host" { type = string }
variable "databricks_workspace_resource_id" { type = string }
variable "log_analytics_workspace_id" { type = string }
variable "users_group_display_name" {
  description = "Databricks account group (synced from Entra, assigned to the workspace) whose members get user units."
  type        = string
}

variable "sources_file" {
  type    = string
  default = "../../config/sources.yaml"
}

variable "secrets_catalog_name" {
  type    = string
  default = "nominal_credentials"
}

variable "secrets_catalog_storage_root" {
  description = "Managed storage for the secrets catalog (needed when the metastore has no root storage)."
  type        = string
  default     = null
}

variable "key_vault_network" {
  type = object({
    default_action = string
    ip_rules       = list(string)
  })
  default = { default_action = "Deny", ip_rules = [] }
}

variable "key_vault_purge_protection" {
  type    = bool
  default = true
}

variable "platform_sp_federated_credentials" {
  description = "Optional OIDC federated credentials for CI (e.g. GitHub Actions) for the platform SP."
  type = list(object({
    display_name = string
    issuer       = string
    subject      = string
  }))
  default = []
}

variable "notifier_custom_domain" {
  type    = string
  default = null
}
