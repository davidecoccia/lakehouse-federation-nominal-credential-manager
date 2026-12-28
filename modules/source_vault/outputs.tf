output "key_vault_id" { value = azurerm_key_vault.this.id }
output "key_vault_name" { value = azurerm_key_vault.this.name }
output "key_vault_uri" { value = azurerm_key_vault.this.vault_uri }
output "schema_full_name" { value = "${var.secrets_catalog_name}.${databricks_schema.secrets.name}" }
