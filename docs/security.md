# Security model

**Priority:** the critical control is *who can read a password*. Who can *set* a password is secondary: the
Credential App may set any user's secret, but can never read one.

## Identities

| Identity | Allowed | Not allowed |
|---|---|---|
| Admin (platform stack) | Azure role assignments on the resource group; Databricks account + metastore admin; create Entra app registrations | Not used day to day |
| **Platform SP** (users stack) | Owner of secret schemas, connections, catalogs; `CREATE CONNECTION`, `CREATE CATALOG` on the metastore; **Key Vault Secrets Officer** on each vault (placeholders, offboarding); reads group members through the Databricks workspace API (workspace admin or group manager, see prerequisites) | Use its credential for anything but Terraform runs |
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
  (the e2e suite checks the state of both stacks). Protect the state backend.
- **Terraform never reads a password.** Placeholders are created and deleted by `modules/user_unit/placeholder.sh`,
  which only lists, sets, recovers, disables and deletes secrets. No plan or apply fetches a secret value, so
  passwords cannot reach state or Terraform logs, even at `TF_LOG=TRACE`. In the Key Vault audit log a `SecretGet`
  by the platform SP is therefore never routine: alert on it.
- **The platform admin is trusted like the platform SP.** The service credentials, the Key Vault connections and
  the secrets catalog are owned by the platform SP, so the admin has no standing access to the credential's
  identity. But the admin who applies `stacks/platform` keeps `CREATE CONNECTION` on each credential and
  `USE CATALOG`, `USE SCHEMA`, `CREATE SCHEMA`, `CREATE VOLUME` on the secrets catalog (needed to add sources), and
  is a metastore admin. With those rights they can create a schema backed by an existing Key Vault connection and
  read the imported secrets. Limit who holds these roles, and alert on schema and connection creation in the
  secrets catalog (`system.access.audit`).
- **No expiry date in Key Vault:** password expiry is owned by the source or the directory (for example Entra
  prompting the user). Stored secrets carry no `exp`, so this project never sends reminders on a clock of its own;
  users update the app after they change the password on the source.

## Design decision: self-service passwords only

This project supports exactly one way for a password to reach Key Vault: each person sets the password of **their
own** database account in the Credential App. This is deliberate. It keeps a single, simple flow, and the database
login stays the person's own.

What this requires of every source:

- **Database-local accounts with an independent password.** The password must not be checked against the
  corporate directory (AD or LDAP), synced from it by an identity-management tool, or kept equal to it by habit.
  Otherwise the vault holds people's corporate passwords, and cached stale values can lock their directory
  accounts. Use least-privilege accounts, read-only by default.
- **Password authentication.** Kerberos and token-mapped accounts (for example Entra ID users mapped in the
  database) cannot log in through a username/password connection.
- **Check it per source at onboarding**, with the DBAs and the directory team. On Oracle, for example:
  `SELECT username, authentication_type, external_name FROM dba_users` (`PASSWORD` is a local account, `GLOBAL`
  is directory-backed, `EXTERNAL` is Kerberos or OS authentication); the `ldap_directory_access` parameter and
  `dsi.ora` / `ldap.ora`; whether a password filter or sync tool pushes directory passwords to the database; and
  whether the database accepts a user's new directory password right after they change it, with no other action.

Not supported: credentials that the person does not set themselves, such as PAM-managed accounts, and proxy
authentication (one technical account connecting on behalf of each user), which is not per-person login.

### Alternative: PAM-managed accounts

Organisations that do not want people to type database passwords at all can use a privileged access management
(PAM) tool instead. Each person gets a second, Databricks-only database account with least-privilege grants, and
the PAM tool sets and rotates its password and syncs it into the source's Key Vault (for example CyberArk Secrets
Hub). The person never knows the password, so there is no Credential App and no welcome email. Per-person audit
on the database is then tied to that Databricks-only account.

This project does not implement it. To adapt the users stack: do not create the placeholder, and have the PAM tool
write each secret under the name the naming module computes (`u-` plus the first 40 hex characters of the SHA-256
of the lower-cased username); the connection, catalog and grants work unchanged.

## Identity of app users

The app identifies the caller from the `X-Forwarded-Email` header set by the Databricks Apps proxy after
workspace SSO (configurable: `X-Forwarded-Preferred-Username`). A caller whose header does not match a username in
the units manifest sees no sources and can write nothing. Requests without the header are rejected.

**Sign out** in the app links to the proxy's `/.auth/sign_out`, which clears only the app's session cookie. A user
still signed in to the workspace is signed back in on the next visit without a prompt; to end access on a shared
machine, sign out of both the app and the workspace.
