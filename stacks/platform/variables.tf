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

variable "platform_sp_workspace_admin" {
  description = <<-EOT
    Add the platform SP to the workspace admins group. Databricks shows group members only to workspace admins
    (and, for account groups, to group managers); the users stack must read the users group's members.
    Leave false if you grant the platform SP the Group manager role on the users group instead.
  EOT
  type        = bool
  default     = false
}

variable "identity_header" {
  description = <<-EOT
    Request header the Credential App reads the caller's username from. It must equal the Databricks username used
    in user_mapping.yaml. x-forwarded-preferred-username carries the Databricks username itself; use it when email
    and username differ in your tenant.
  EOT
  type        = string
  default     = "x-forwarded-email"
}

variable "max_password_length" {
  type    = number
  default = 256
}

variable "sources_file" {
  type    = string
  default = "../../config/sources.yaml"
}

variable "secrets_catalog_name" {
  type    = string
  default = "nominal_credentials"
}

variable "catalog_workspace_ids" {
  description = <<-EOT
    Approved workspaces (IDs) the secrets catalog is bound to: the workspace that runs the Credential App and every
    workspace where users query their catalogs. Pass the same list to the users stack.
  EOT
  type        = list(number)

  validation {
    condition     = length(var.catalog_workspace_ids) > 0
    error_message = "catalog_workspace_ids must list at least one approved workspace: the secrets catalog is ISOLATED."
  }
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
