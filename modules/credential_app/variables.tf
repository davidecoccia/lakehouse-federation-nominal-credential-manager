variable "app_name" {
  type    = string
  default = "nominal-credential-app"
}
variable "app_source_dir" { type = string }
variable "tenant_id" { type = string }
variable "users_group_name" { type = string }
variable "manifest_path" { type = string }
variable "manifest_volume_full_name" { type = string }

variable "sources" {
  description = "source name => {display_name, vault_uri, password_lifetime_days}"
  type = map(object({
    display_name           = string
    vault_uri              = string
    password_lifetime_days = number
  }))
}

variable "identity_header" {
  type    = string
  default = "x-forwarded-email"
}

variable "max_password_length" {
  type    = number
  default = 256
}

variable "secret_scope_name" {
  type    = string
  default = "nominal-credential-app"
}
