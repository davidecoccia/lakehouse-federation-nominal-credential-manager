resource "azurerm_key_vault" "this" {
  name                       = var.key_vault_name
  resource_group_name        = var.resource_group_name
  location                   = var.location
  tenant_id                  = var.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  purge_protection_enabled   = var.purge_protection_enabled
  soft_delete_retention_days = 90

  network_acls {
    default_action = var.network.default_action
    bypass         = "AzureServices"
    ip_rules       = var.network.ip_rules
  }
}

resource "azurerm_monitor_diagnostic_setting" "kv" {
  name                       = "to-log-analytics"
  target_resource_id         = azurerm_key_vault.this.id
  log_analytics_workspace_id = var.log_analytics_workspace_id

  enabled_log {
    category = "AuditEvent"
  }
}

resource "azurerm_databricks_access_connector" "reader" {
  name                = "${var.key_vault_name}-reader"
  resource_group_name = var.resource_group_name
  location            = var.location
  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_role_assignment" "reader" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_databricks_access_connector.reader.identity[0].principal_id
}

# Placeholders (create), offboarding (delete) and Terraform refresh (get). See docs/security.md.
resource "azurerm_role_assignment" "platform_sp" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = var.platform_sp_object_id
}

# The users stack resolves the vault (ARM GET) before writing placeholders; no other ARM access is needed.
resource "azurerm_role_assignment" "platform_sp_reader" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Reader"
  principal_id         = var.platform_sp_object_id
}

resource "databricks_credential" "reader" {
  name    = "${var.source_name}_kv_reader"
  purpose = "SERVICE"
  # Owned by the platform SP: an admin owning it could read every password through the credential's identity.
  owner = var.platform_sp_application_id
  # Allows changing the owner while the Key Vault connection depends on the credential.
  force_update = true
  comment      = "Read-only access to ${var.key_vault_name}. Managed by nominal-credential-manager."
  azure_managed_identity {
    access_connector_id = azurerm_databricks_access_connector.reader.id
  }
  depends_on = [azurerm_role_assignment.reader]
}

# The credential is owned by the platform SP; the admin may only create the Key Vault connection on it.
resource "databricks_grant" "deployer_credential" {
  credential = databricks_credential.reader.name
  principal  = var.deployer_user_name
  privileges = ["CREATE_CONNECTION"]
}

resource "databricks_connection" "key_vault" {
  depends_on      = [databricks_grant.deployer_credential]
  name            = "${var.source_name}_key_vault"
  connection_type = "AZURE_KEY_VAULT"
  owner           = var.platform_sp_application_id
  comment         = "Key Vault backing ${var.secrets_catalog_name}.${var.source_name}. Managed by nominal-credential-manager."
  options = {
    vault_name = azurerm_key_vault.this.name
    credential = databricks_credential.reader.name
  }
}

resource "databricks_grants" "key_vault_connection" {
  foreign_connection = databricks_connection.key_vault.name
  grant {
    principal  = var.platform_sp_application_id
    privileges = ["USE_CONNECTION"]
  }
}

resource "databricks_schema" "secrets" {
  catalog_name = var.secrets_catalog_name
  name         = var.source_name
  owner        = var.platform_sp_application_id
  comment      = "External secrets for ${var.source_name} (Key Vault ${var.key_vault_name}). Managed by nominal-credential-manager."

  secret_storage {
    storage_type    = "STORAGE_TYPE_EXTERNAL"
    connection_name = databricks_connection.key_vault.name
  }
}
