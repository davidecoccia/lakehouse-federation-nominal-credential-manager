terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
    random     = { source = "hashicorp/random", version = "~> 3.7" }
  }
}
