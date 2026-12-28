output "host" { value = azurerm_postgresql_flexible_server.this.fqdn }
output "admin_user" { value = "e2eadmin" }
output "admin_password" {
  value     = random_password.admin.result
  sensitive = true
}
