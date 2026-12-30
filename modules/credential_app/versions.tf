terraform {
  required_version = ">= 1.11"
  required_providers {
    azuread    = { source = "hashicorp/azuread", version = "~> 3.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
    time       = { source = "hashicorp/time", version = "~> 0.12" }
  }
}
