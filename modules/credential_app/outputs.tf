output "app_name" { value = databricks_app.this.name }
output "app_url" { value = databricks_app.this.url }
output "writer_sp_object_id" { value = azuread_service_principal.writer.object_id }
output "source_code_path" { value = "/Workspace${local.app_path}" } # path form expected by `databricks apps deploy`
