variable "databricks_host" { type = string }
variable "users_group_display_name" {
  description = "Databricks account group (synced from Entra, assigned to the workspace)."
  type        = string
}
variable "include_service_principals" {
  description = "Also give units to service principals in the group (keyed by application ID). Off by default."
  type        = bool
  default     = false
}
variable "secrets_catalog_name" { type = string }
variable "manifest_volume_path" { type = string }

variable "sources_file" {
  type    = string
  default = "../../config/sources.yaml"
}

variable "user_mapping_file" {
  type    = string
  default = "../../config/user_mapping.yaml"
}

variable "object_prefix" {
  type    = string
  default = "fed"
}

variable "catalog_privileges" {
  type    = list(string)
  default = ["USE_CATALOG", "USE_SCHEMA", "SELECT"]
}

variable "catalog_workspace_ids" {
  description = "Approved workspaces (IDs) the user catalogs are bound to. Same list as the platform stack's."
  type        = list(number)

  validation {
    condition     = length(var.catalog_workspace_ids) > 0
    error_message = "catalog_workspace_ids must list at least one approved workspace: user catalogs are always ISOLATED."
  }
}
