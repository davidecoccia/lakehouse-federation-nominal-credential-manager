variable "name_prefix" {
  description = "Globally-unique prefix for ACS and Logic App names, e.g. ncm-contoso."
  type        = string
}
variable "resource_group_name" { type = string }
variable "location" { type = string }
variable "app_url" { type = string }

variable "vaults" {
  description = "source name => Key Vault resource ID."
  type        = map(string)
}

variable "data_location" {
  type    = string
  default = "Europe"
}

variable "custom_domain" {
  description = "Optional customer-verified sender domain (DNS verification is manual, see docs/deployment.md)."
  type        = string
  default     = null
}
