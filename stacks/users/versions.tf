terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
    random     = { source = "hashicorp/random", version = "~> 3.7" }
  }
}

# Run as the platform SP (ARM_CLIENT_ID / ARM_TENANT_ID + ARM_USE_OIDC or ARM_CLIENT_SECRET).
provider "azurerm" {
  subscription_id = var.subscription_id
  # The platform SP only has roles on the vaults: do not try to register resource providers.
  resource_provider_registrations = "none"
  features {
    key_vault {
      purge_soft_delete_on_destroy = false
      recover_soft_deleted_secrets = true
    }
  }
}

provider "databricks" {
  host = var.databricks_host
}
