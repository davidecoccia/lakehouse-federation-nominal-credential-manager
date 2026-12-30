variable "source_name" { type = string }
variable "username" { type = string }
variable "db_username" { type = string }
variable "secret_name" { type = string }
variable "object_name" { type = string }
variable "key_vault_name" { type = string }
variable "secrets_catalog_name" { type = string }
variable "connection_type" { type = string }
variable "connection_options" { type = map(string) }
variable "catalog_options" { type = map(string) }
variable "catalog_privileges" { type = list(string) }

variable "workspace_ids" {
  description = "Workspaces the ISOLATED catalog is bound to; it is reachable from no other workspace."
  type        = list(number)

  validation {
    condition     = length(var.workspace_ids) > 0
    error_message = "Bind every user catalog to at least one approved workspace."
  }
}
