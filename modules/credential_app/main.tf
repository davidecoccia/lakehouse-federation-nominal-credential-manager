data "databricks_current_user" "deployer" {}
data "azuread_client_config" "current" {}

locals {
  app_path = "${data.databricks_current_user.deployer.home}/${var.app_name}"
  app_files = setunion(
    fileset(var.app_source_dir, "credential_app/*.py"),
    fileset(var.app_source_dir, "credential_app/templates/*.html"),
    fileset(var.app_source_dir, "credential_app/static/*.css"),
    toset(["app.yaml", "requirements.txt"]),
  )
  app_config = {
    sources             = var.sources
    manifest_path       = var.manifest_path
    identity_header     = var.identity_header
    max_password_length = var.max_password_length
    writes_per_minute   = 5
    tenant_id           = var.tenant_id
    writer_client_id    = azuread_application.writer.client_id
  }
}

resource "azuread_application" "writer" {
  display_name = "${var.app_name}-writer"
  owners       = [data.azuread_client_config.current.object_id]
}

resource "azuread_service_principal" "writer" {
  client_id = azuread_application.writer.client_id
  owners    = [data.azuread_client_config.current.object_id]
}

resource "time_rotating" "writer_secret" {
  rotation_days = 180
}

resource "azuread_application_password" "writer" {
  application_id = azuread_application.writer.id
  display_name   = "databricks-app"
  rotate_when_changed = {
    rotation = time_rotating.writer_secret.id
  }
}

resource "databricks_secret_scope" "app" {
  name = var.secret_scope_name
}

resource "databricks_secret" "writer" {
  scope        = databricks_secret_scope.app.name
  key          = "writer-client-secret"
  string_value = azuread_application_password.writer.value
}

resource "databricks_directory" "app" {
  for_each = toset(["", "/credential_app", "/credential_app/templates", "/credential_app/static"])
  path     = "${local.app_path}${each.value}"
}

resource "databricks_workspace_file" "code" {
  for_each   = local.app_files
  depends_on = [databricks_directory.app]
  source     = "${var.app_source_dir}/${each.value}"
  path       = "${local.app_path}/${each.value}"
}

resource "databricks_workspace_file" "config" {
  depends_on     = [databricks_directory.app]
  content_base64 = base64encode(jsonencode(local.app_config))
  path           = "${local.app_path}/config.json"
}

resource "databricks_app" "this" {
  name             = var.app_name
  description      = "Self-service update of personal database passwords (set-only)."
  source_code_path = local.app_path
  resources = [
    {
      name   = "writer-client-secret"
      secret = { scope = databricks_secret_scope.app.name, key = databricks_secret.writer.key, permission = "READ" }
    },
    {
      name = "manifest"
      uc_securable = {
        securable_type      = "VOLUME"
        securable_full_name = var.manifest_volume_full_name
        permission          = "READ_VOLUME"
      }
    },
  ]
  depends_on = [databricks_workspace_file.code, databricks_workspace_file.config]
}

resource "databricks_permissions" "app" {
  app_name = databricks_app.this.name
  access_control {
    group_name       = var.users_group_name
    permission_level = "CAN_USE"
  }
}
