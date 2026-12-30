# Prerequisites

This project assumes that the surrounding Azure and Azure Databricks environment is already **secure and
compliant** with your organisation's policies. It does not create networks, private endpoints or DNS zones, and it
does not harden the workspace.

## Provided by you (assumed secure)

- Azure networking in place: Key Vault private endpoints and DNS; connectivity from Databricks compute (serverless
  NCC or VNet-injected workspace) to each source.
- Azure Databricks Premium workspace with Unity Catalog; Unity Catalog secrets with Key Vault backing, Databricks
  Apps and the Lakehouse Federation connector for each source available in the region (Teradata: DBR 16.1+ or
  pro/serverless SQL warehouse, TD2 authentication only).
- The Entra group synced to the Databricks account (SCIM or automatic identity management) and assigned to the
  workspace. Group membership is read from Databricks, so changes in Entra reach the users stack after the sync.
- Per-person **database-local accounts whose password is independent of the corporate directory** (not checked
  against AD/LDAP, not synced, not kept equal by users), on every source. Check each source at onboarding; see
  [Design decision: self-service passwords only](security.md#design-decision-self-service-passwords-only).
- End users are not metastore admins. A metastore admin can see every user's catalog and grant themselves access to
  it. Check the metastore owner: if it is a broad group such as `account users`, every user is a metastore admin.
- Log Analytics workspace with Microsoft Sentinel enabled.
- Tools: Terraform ≥ 1.11; providers `azurerm` 4.x, `azuread`, `databricks` (with `secret_storage` on schemas),
  `time`; Azure CLI and bash on the machine that runs `stacks/users`; Databricks CLI; Python 3.11.

## Network paths this project relies on

- The Terraform runner for `stacks/users` needs data-plane network access to the vaults (it creates the
  placeholder secrets).
- Unity Catalog must reach each vault (serverless NCC private endpoint, or whatever Key Vault firewall settings
  your network policy allows).
- The Credential App (serverless) must reach each vault to set secrets.
- The notifier's Logic App (Consumption) reads secret metadata over the vault data plane. Consumption
  Logic Apps are not a Key Vault trusted service and cannot use private endpoints, so with the default
  `key_vault_network = { default_action = "Deny" }` welcome emails fail with 403. Allow the Logic App's outbound IP
  addresses for your region in `key_vault_network.ip_rules`, or replace the Logic App with one that has network
  access to the vaults (for example Logic App Standard with VNet integration). Those outbound IPs are shared by
  every Azure customer in the region; see [Key Vault network exposure](security.md#key-vault-network-exposure).

## Compute used by end users

Users must query their catalogs from **serverless or standard access mode** compute (SQL warehouses, serverless
notebooks, standard clusters). Dedicated (single-user) compute requires the caller to own the connection, and the
connections are owned by the platform service principal.

## Rights of the admin who applies `stacks/platform`

- Owner, or User Access Administrator + Contributor, on the resource group (custom roles, role assignments).
- Entra rights to create app registrations (platform SP and writer SP).
- Databricks account admin and metastore admin (metastore grants, service credentials, connections, catalogs).

No Microsoft Graph permission is needed: group membership is read from the Databricks account group.

## Reading the users group (platform SP)

Databricks returns a group's members only to workspace admins and, for account groups, to the group's managers.
The users stack runs as the platform SP and must read the members, so choose one:

- set `platform_sp_workspace_admin = true` in `stacks/platform`, which adds the platform SP to the workspace
  `admins` group; or
- grant the platform SP the **Group manager** role on the users group (account console → Groups → the group →
  Permissions) and leave the variable `false`.

The end-to-end suite verifies the first option. The second is the narrower grant but is not covered by the suite
(it needs an account-level group, which the sandbox cannot create).
