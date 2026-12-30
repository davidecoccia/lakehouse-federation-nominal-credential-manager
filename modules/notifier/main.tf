locals {
  logic_app_name = "${var.name_prefix}-notifier"
  managed_domain = var.custom_domain == null
}

resource "azurerm_email_communication_service" "this" {
  name                = "${var.name_prefix}-email"
  resource_group_name = var.resource_group_name
  data_location       = var.data_location
}

resource "azurerm_email_communication_service_domain" "this" {
  name              = local.managed_domain ? "AzureManagedDomain" : var.custom_domain
  email_service_id  = azurerm_email_communication_service.this.id
  domain_management = local.managed_domain ? "AzureManaged" : "CustomerManaged"
}

resource "azurerm_communication_service" "this" {
  name                = "${var.name_prefix}-acs"
  resource_group_name = var.resource_group_name
  data_location       = var.data_location
}

resource "azurerm_communication_service_email_domain_association" "this" {
  communication_service_id = azurerm_communication_service.this.id
  email_service_domain_id  = azurerm_email_communication_service_domain.this.id
}

locals {
  sender_address = "DoNotReply@${azurerm_email_communication_service_domain.this.from_sender_domain}"
  template = {
    "$schema"      = "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#"
    contentVersion = "1.0.0.0"
    resources = [{
      type       = "Microsoft.Logic/workflows"
      apiVersion = "2019-05-01"
      name       = local.logic_app_name
      location   = var.location
      identity   = { type = "SystemAssigned" }
      properties = {
        state      = "Enabled"
        definition = jsondecode(file("${path.module}/workflow.json"))
        parameters = {
          acsEndpoint   = { value = "https://${azurerm_communication_service.this.hostname}" }
          senderAddress = { value = local.sender_address }
          appUrl        = { value = var.app_url }
          managedByTag  = { value = "nominal-credential-manager" }
          # Only these vaults are ever called: an event naming any other vault is ignored.
          vaultNames = { value = sort([for id in values(var.vaults) : lower(basename(id))]) }
        }
      }
    }]
    outputs = {
      principalId = {
        type  = "string"
        value = "[reference(resourceId('Microsoft.Logic/workflows', '${local.logic_app_name}'), '2019-05-01', 'full').identity.principalId]"
      }
      callbackUrl = {
        type  = "string"
        value = "[listCallbackUrl(resourceId('Microsoft.Logic/workflows/triggers', '${local.logic_app_name}', 'manual'), '2019-05-01').value]"
      }
    }
  }
}

resource "azurerm_resource_group_template_deployment" "workflow" {
  name                = "${local.logic_app_name}-deploy"
  resource_group_name = var.resource_group_name
  deployment_mode     = "Incremental"
  template_content    = jsonencode(local.template)
  depends_on          = [azurerm_communication_service_email_domain_association.this]
}

locals {
  workflow_outputs = jsondecode(azurerm_resource_group_template_deployment.workflow.output_content)
}

resource "azurerm_role_assignment" "acs_send" {
  scope                = azurerm_communication_service.this.id
  role_definition_name = "Communication and Email Service Owner"
  principal_id         = local.workflow_outputs.principalId.value
}

resource "azurerm_eventgrid_system_topic" "vault" {
  for_each            = var.vaults
  name                = "${var.name_prefix}-${replace(each.key, "_", "-")}-kv-events"
  resource_group_name = var.resource_group_name
  location            = var.location
  source_resource_id  = each.value
  topic_type          = "Microsoft.KeyVault.vaults"
}

resource "azurerm_eventgrid_system_topic_event_subscription" "vault" {
  for_each             = var.vaults
  name                 = "new-version-to-logic-app"
  system_topic         = azurerm_eventgrid_system_topic.vault[each.key].name
  resource_group_name  = var.resource_group_name
  included_event_types = ["Microsoft.KeyVault.SecretNewVersionCreated"]

  webhook_endpoint {
    url                  = local.workflow_outputs.callbackUrl.value
    max_events_per_batch = 1
  }
}
