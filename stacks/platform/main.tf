data "azurerm_client_config" "current" {}
data "azurerm_resource_group" "this" { name = var.resource_group_name }
data "databricks_current_metastore" "this" {}
data "databricks_current_user" "deployer" {}
data "azuread_client_config" "current" {}

locals {
  sources = yamldecode(file(var.sources_file)).sources
}

# --- Platform SP: runs the users stack, owns secret schemas, connections and catalogs ---
resource "azuread_application" "platform" {
  display_name = "${var.name_prefix}-platform"
  owners       = [data.azuread_client_config.current.object_id]
}

resource "azuread_service_principal" "platform" {
  client_id = azuread_application.platform.client_id
  owners    = [data.azuread_client_config.current.object_id]
}

resource "azuread_application_federated_identity_credential" "platform" {
  for_each       = { for c in var.platform_sp_federated_credentials : c.display_name => c }
  application_id = azuread_application.platform.id
  display_name   = each.value.display_name
  issuer         = each.value.issuer
  subject        = each.value.subject
  audiences      = ["api://AzureADTokenExchange"]
}

resource "databricks_service_principal" "platform" {
  application_id = azuread_application.platform.client_id
  display_name   = "${var.name_prefix}-platform"
  # Needed to call workspace APIs (group members, Unity Catalog, files). No SQL or cluster entitlements.
  workspace_access = true
}

data "databricks_group" "admins" {
  count        = var.platform_sp_workspace_admin ? 1 : 0
  display_name = "admins"
}

resource "databricks_group_member" "platform_admin" {
  count     = var.platform_sp_workspace_admin ? 1 : 0
  group_id  = data.databricks_group.admins[0].id
  member_id = databricks_service_principal.platform.id
}

resource "databricks_grant" "platform_metastore" {
  metastore  = data.databricks_current_metastore.this.id
  principal  = databricks_service_principal.platform.application_id
  privileges = ["CREATE_CONNECTION", "CREATE_CATALOG"]
}

# --- Secrets catalog + manifest volume ---
resource "databricks_catalog" "secrets" {
  name           = var.secrets_catalog_name
  storage_root   = var.secrets_catalog_storage_root
  owner          = databricks_service_principal.platform.application_id
  isolation_mode = "ISOLATED" # reachable only from the workspaces bound below
  comment        = "Key Vault-backed personal DB passwords. Managed by nominal-credential-manager."
}

resource "databricks_workspace_binding" "secrets" {
  for_each       = toset([for id in var.catalog_workspace_ids : tostring(id)])
  securable_name = databricks_catalog.secrets.name
  workspace_id   = each.value
}

# Ownership moves to the platform SP at creation; the admin running this stack keeps only what it needs to
# create the schemas and the volume below. No READ SECRET on the existing schemas, but CREATE SCHEMA lets the admin
# create objects that reach the vaults: the admin is trusted like the platform SP (see docs/security.md).
resource "databricks_grant" "deployer_secrets_catalog" {
  # An ISOLATED catalog is unreachable until it is bound: everything inside it waits for the binding (the schemas,
  # the volume and the source vaults all depend on this grant).
  depends_on = [databricks_workspace_binding.secrets]
  catalog    = databricks_catalog.secrets.name
  principal  = data.databricks_current_user.deployer.user_name
  privileges = ["USE_CATALOG", "USE_SCHEMA", "CREATE_SCHEMA", "CREATE_VOLUME"]
}

resource "databricks_schema" "admin" {
  depends_on   = [databricks_grant.deployer_secrets_catalog]
  catalog_name = databricks_catalog.secrets.name
  name         = "admin"
  owner        = databricks_service_principal.platform.application_id
}

resource "databricks_volume" "manifest" {
  catalog_name = databricks_catalog.secrets.name
  schema_name  = databricks_schema.admin.name
  name         = "manifest"
  volume_type  = "MANAGED"
  owner        = databricks_service_principal.platform.application_id
}

# --- Per source ---
module "source_vault" {
  source     = "../../modules/source_vault"
  for_each   = local.sources
  depends_on = [databricks_grant.deployer_secrets_catalog]

  source_name                = each.key
  key_vault_name             = each.value.key_vault_name
  resource_group_name        = var.resource_group_name
  location                   = var.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  log_analytics_workspace_id = var.log_analytics_workspace_id
  secrets_catalog_name       = databricks_catalog.secrets.name
  platform_sp_object_id      = azuread_service_principal.platform.object_id
  platform_sp_application_id = databricks_service_principal.platform.application_id
  deployer_user_name         = data.databricks_current_user.deployer.user_name
  purge_protection_enabled   = var.key_vault_purge_protection
  network                    = var.key_vault_network
}

# --- Credential App ---
module "credential_app" {
  source = "../../modules/credential_app"

  app_source_dir            = abspath("${path.root}/../../app")
  identity_header           = var.identity_header
  max_password_length       = var.max_password_length
  tenant_id                 = data.azurerm_client_config.current.tenant_id
  users_group_name          = var.users_group_display_name
  manifest_path             = "${databricks_volume.manifest.volume_path}/manifest.json"
  manifest_volume_full_name = "${databricks_catalog.secrets.name}.${databricks_schema.admin.name}.${databricks_volume.manifest.name}"
  sources = {
    for name, s in local.sources : name => {
      display_name = s.display_name
      vault_uri    = module.source_vault[name].key_vault_uri
    }
  }
}

# --- Custom Key Vault roles (data actions only) ---
resource "azurerm_role_definition" "writer" {
  name        = "${var.name_prefix} Key Vault Secret Setter"
  scope       = data.azurerm_resource_group.this.id
  description = "Set secrets and read their metadata. Cannot read values."
  permissions {
    data_actions = [
      "Microsoft.KeyVault/vaults/secrets/setSecret/action",
      "Microsoft.KeyVault/vaults/secrets/readMetadata/action",
    ]
  }
  assignable_scopes = [data.azurerm_resource_group.this.id]
}

resource "azurerm_role_definition" "notifier" {
  name        = "${var.name_prefix} Key Vault Secret Metadata Reader"
  scope       = data.azurerm_resource_group.this.id
  description = "Read secret metadata. Cannot read values."
  permissions {
    data_actions = ["Microsoft.KeyVault/vaults/secrets/readMetadata/action"]
  }
  assignable_scopes = [data.azurerm_resource_group.this.id]
}

resource "azurerm_role_assignment" "writer" {
  for_each           = module.source_vault
  scope              = each.value.key_vault_id
  role_definition_id = azurerm_role_definition.writer.role_definition_resource_id
  principal_id       = module.credential_app.writer_sp_object_id
}

# --- Notifier: welcome email when a user is onboarded (placeholder secret created) ---
module "notifier" {
  source = "../../modules/notifier"

  name_prefix         = var.name_prefix
  resource_group_name = var.resource_group_name
  location            = var.location
  app_url             = module.credential_app.app_url
  vaults              = { for name, m in module.source_vault : name => m.key_vault_id }
  custom_domain       = var.notifier_custom_domain
}

moved {
  from = module.expiry_notifier
  to   = module.notifier
}

resource "azurerm_role_assignment" "notifier" {
  for_each           = module.source_vault
  scope              = each.value.key_vault_id
  role_definition_id = azurerm_role_definition.notifier.role_definition_resource_id
  principal_id       = module.notifier.logic_app_principal_id
}

# --- Databricks audit logs to Log Analytics / Sentinel ---
data "azurerm_monitor_diagnostic_categories" "workspace" {
  resource_id = var.databricks_workspace_resource_id
}

resource "azurerm_monitor_diagnostic_setting" "workspace" {
  name                       = "${var.name_prefix}-to-log-analytics"
  target_resource_id         = var.databricks_workspace_resource_id
  log_analytics_workspace_id = var.log_analytics_workspace_id
  dynamic "enabled_log" {
    for_each = data.azurerm_monitor_diagnostic_categories.workspace.log_category_types
    content {
      category = enabled_log.value
    }
  }
}
