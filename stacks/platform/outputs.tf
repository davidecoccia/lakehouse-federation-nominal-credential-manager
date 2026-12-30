output "platform_sp_application_id" { value = databricks_service_principal.platform.application_id }
output "platform_sp_object_id" { value = azuread_service_principal.platform.object_id }
output "secrets_catalog_name" { value = databricks_catalog.secrets.name }
output "manifest_volume_path" { value = databricks_volume.manifest.volume_path }
output "app_name" { value = module.credential_app.app_name }
output "app_url" { value = module.credential_app.app_url }
output "app_source_code_path" { value = module.credential_app.source_code_path }
output "logic_app_name" { value = module.notifier.logic_app_name }
output "key_vaults" { value = { for name, m in module.source_vault : name => m.key_vault_name } }
output "catalog_workspace_ids" { value = var.catalog_workspace_ids }
