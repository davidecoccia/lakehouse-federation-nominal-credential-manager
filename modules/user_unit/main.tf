# The placeholder value is ephemeral and written with value_wo: it is never stored in state, and the real
# password (written later by the Credential App) is never read into state either.
ephemeral "random_password" "placeholder" {
  length  = 48
  special = false
}

resource "azurerm_key_vault_secret" "this" {
  name             = var.secret_name
  key_vault_id     = var.key_vault_id
  value_wo         = ephemeral.random_password.placeholder.result
  value_wo_version = 1
  content_type     = "password"
  tags = {
    owner        = var.username
    source       = var.source_name
    status       = "placeholder"
    "managed-by" = "nominal-credential-manager"
  }

  lifecycle {
    ignore_changes = [tags, expiration_date, not_before_date, content_type]
  }
}

# Lookup by name makes Unity Catalog import the new external secret before the connection references it.
data "databricks_secret_uc" "this" {
  full_name  = "${var.secrets_catalog_name}.${var.source_name}.${var.secret_name}"
  depends_on = [azurerm_key_vault_secret.this]
}

resource "databricks_connection" "this" {
  name            = var.object_name
  connection_type = var.connection_type
  comment         = "Named connection for ${var.username}. Managed by nominal-credential-manager."
  options = merge(var.connection_options, {
    user     = var.db_username
    password = "{{secrets/${data.databricks_secret_uc.this.full_name}}}"
  })
}

resource "databricks_catalog" "this" {
  name            = var.object_name
  connection_name = databricks_connection.this.name
  options         = var.catalog_options
  isolation_mode  = length(var.workspace_ids) > 0 ? "ISOLATED" : "OPEN"
  force_destroy   = true
  comment         = "Foreign catalog for ${var.username} on ${var.source_name}. Managed by nominal-credential-manager."
}

resource "databricks_workspace_binding" "this" {
  for_each       = toset([for id in var.workspace_ids : tostring(id)])
  securable_name = databricks_catalog.this.name
  workspace_id   = each.value
}

# Authoritative: any grant added by hand on a user catalog is removed on the next apply.
resource "databricks_grants" "this" {
  catalog = databricks_catalog.this.name
  grant {
    principal  = var.username
    privileges = var.catalog_privileges
  }
}
