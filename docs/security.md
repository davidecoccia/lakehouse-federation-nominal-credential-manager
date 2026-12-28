# Security model

**Priority:** the critical control is *who can read a password*. Who can *set* a password is secondary: the
Credential App may set any user's secret, but can never read one.

## Identities

| Identity | Allowed | Not allowed |
|---|---|---|
| Admin (platform stack) | Azure role assignments on the resource group; Databricks account + metastore admin; create Entra app registrations | Not used day to day |
| **Platform SP** (users stack) | Owner of secret schemas, connections, catalogs; `CREATE CONNECTION`, `CREATE CATALOG` on the metastore; **Key Vault Secrets Officer** on each vault; reads group members through the Databricks workspace API | Use its credential for anything but Terraform runs |
| Access Connector MI (service credential) | Key Vault get/list (Unity Catalog runtime reads) | Any write |
| **Writer SP** (Credential App) | Custom Key Vault role: `secrets/setSecret/action` + `secrets/readMetadata/action` on the vaults | get (value), list, delete |
| Logic App MI | Custom Key Vault role: `secrets/readMetadata/action`; send email via ACS | Read values |
| End users | `CAN_USE` on the app; on their own catalog: `USE CATALOG`, `USE SCHEMA`, `SELECT` (configurable) | Any privilege on any secret; `BROWSE` or anything on other users' catalogs |

## Trust boundaries

- **The platform SP is the most sensitive identity.** As connection owner it must hold `READ SECRET` (a Unity
  Catalog requirement), so it can technically read passwords through Unity Catalog; granting it Key Vault
  Secrets Officer (needed by Terraform for placeholders and offboarding) adds no new capability. Protect its
  credential: prefer OIDC federation from CI, and never use it as a person.
- **The writer SP can overwrite but never read passwords.** The worst it can do is replace a password, which
  breaks that user's queries until they set it again.
- **The app code is part of the trust boundary.** Anyone able to modify it could capture typed passwords. The code
  is uploaded to the deployer's home folder (not `/Shared`); only admins may hold `CAN_MANAGE` on the app or write
  access to that folder.
- **Terraform state** holds the writer SP client secret and the Logic App callback URL, never user passwords
  (placeholders are written with the write-only `value_wo` argument; the e2e suite checks the state). Protect the
  state backend.
- **Never enable Terraform debug logging on the users stack.** On every plan and apply the azurerm provider
  refreshes each placeholder secret, which reads the current value from Key Vault. The value is not stored in
  state, but with `TF_LOG` / `TF_LOG_PROVIDER` at `DEBUG` or `TRACE` the provider logs full HTTP responses, so every
  user's password would land in the run logs. The same refresh records a `SecretGet` by the platform SP per unit in
  the Key Vault audit log on every run: alert on platform SP `SecretGet` events outside scheduled runs.
- **The platform admin is trusted like the platform SP.** The service credentials, the Key Vault connections and
  the secrets catalog are owned by the platform SP, so the admin has no standing access to the credential's
  identity. But the admin who applies `stacks/platform` keeps `CREATE CONNECTION` on each credential and
  `USE CATALOG`, `USE SCHEMA`, `CREATE SCHEMA`, `CREATE VOLUME` on the secrets catalog (needed to add sources), and
  is a metastore admin. With those rights they can create a schema backed by an existing Key Vault connection and
  read the imported secrets. Limit who holds these roles, and alert on schema and connection creation in the
  secrets catalog (`system.access.audit`).
- **Key Vault expiry is informational for reads:** an expired secret still works until the DB password itself
  expires on the source.

## Identity of app users

The app identifies the caller from the `X-Forwarded-Email` header set by the Databricks Apps proxy after
workspace SSO (configurable: `X-Forwarded-Preferred-Username`). A caller whose header does not match a username in
the units manifest sees no sources and can write nothing. Requests without the header are rejected.
