# The placeholder is written by a script that never reads a secret value, so Terraform never fetches a real
# password: not into state, and not into logs (a provider-managed secret would be read back on every refresh).
resource "terraform_data" "placeholder" {
  input            = { vault_name = var.key_vault_name, secret_name = var.secret_name }
  triggers_replace = [var.key_vault_name, var.secret_name]

  provisioner "local-exec" {
    command = "bash ${path.module}/placeholder.sh create"
    environment = {
      VAULT_NAME  = var.key_vault_name
      SECRET_NAME = var.secret_name
      OWNER       = var.username
      SOURCE      = var.source_name
    }
  }

  provisioner "local-exec" {
    when    = destroy
    command = "bash ${path.module}/placeholder.sh delete"
    environment = {
      VAULT_NAME  = self.input.vault_name
      SECRET_NAME = self.input.secret_name
    }
  }
}

# Lookup by name makes Unity Catalog import the new external secret before the connection references it.
data "databricks_secret_uc" "this" {
  full_name  = "${var.secrets_catalog_name}.${var.source_name}.${var.secret_name}"
  depends_on = [terraform_data.placeholder]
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
  isolation_mode  = "ISOLATED" # reachable only from the workspaces bound below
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
  depends_on = [databricks_workspace_binding.this] # an ISOLATED catalog is unreachable until it is bound
  catalog    = databricks_catalog.this.name
  grant {
    principal  = var.username
    privileges = var.catalog_privileges
  }
}
