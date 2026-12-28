locals {
  sources = yamldecode(file(var.sources_file)).sources
  mapping = yamldecode(file(var.user_mapping_file)).user_mapping
}

# Group membership comes from the Databricks account group (synced from Entra by SCIM or automatic identity
# management): no Microsoft Graph permission is needed. recursive = true flattens nested groups.
data "databricks_group" "users" {
  display_name = var.users_group_display_name
  recursive    = true
}

data "databricks_user" "member" {
  for_each = toset(data.databricks_group.users.users)
  user_id  = each.value
}

data "databricks_service_principal" "member" {
  for_each = var.include_service_principals ? toset(data.databricks_group.users.service_principals) : toset([])
  scim_id  = each.value
}

data "azurerm_key_vault" "source" {
  for_each            = local.sources
  name                = each.value.key_vault_name
  resource_group_name = var.resource_group_name
}

module "selection" {
  source       = "../../modules/unit_selection"
  source_names = keys(local.sources)
  group_usernames = concat(
    [for u in data.databricks_user.member : u.user_name],
    [for sp in data.databricks_service_principal.member : sp.application_id],
  )
  user_mapping  = local.mapping
  object_prefix = var.object_prefix
}

module "unit" {
  source   = "../../modules/user_unit"
  for_each = module.selection.units

  source_name          = each.value.source
  username             = each.value.username
  db_username          = each.value.db_username
  secret_name          = each.value.secret_name
  object_name          = each.value.object_name
  key_vault_id         = data.azurerm_key_vault.source[each.value.source].id
  secrets_catalog_name = var.secrets_catalog_name
  connection_type      = local.sources[each.value.source].connection_type
  connection_options   = { for k, v in local.sources[each.value.source].connection_options : k => tostring(v) }
  catalog_options      = { for k, v in try(local.sources[each.value.source].catalog_options, {}) : k => tostring(v) }
  catalog_privileges   = var.catalog_privileges
  workspace_ids        = var.catalog_workspace_ids
}

locals {
  manifest = {
    version = 1
    users = {
      for username in distinct([for u in module.selection.units : u.username]) : username => [
        for key, u in module.selection.units : {
          source      = u.source
          secret_name = u.secret_name
          catalog     = module.unit[key].catalog_name
        } if u.username == username
      ]
    }
  }
}

resource "databricks_file" "manifest" {
  path           = "${var.manifest_volume_path}/manifest.json"
  content_base64 = base64encode(jsonencode(local.manifest))
}
