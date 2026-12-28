terraform {
  required_version = ">= 1.11"
  required_providers {
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
  }
}

# Run as the platform SP: the databricks provider uses its credentials (for example DATABRICKS_AUTH_TYPE plus
# ARM_CLIENT_ID / ARM_TENANT_ID / ARM_CLIENT_SECRET or OIDC), and the Azure CLI must be logged in as the same SP
# (modules/user_unit/placeholder.sh writes the placeholder secrets).
provider "databricks" {
  host = var.databricks_host
}
