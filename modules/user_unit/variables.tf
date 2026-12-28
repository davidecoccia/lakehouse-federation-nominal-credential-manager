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
  description = "If non-empty, the catalog is ISOLATED and bound to these workspaces only."
  type        = list(number)
  default     = []
}
