# Security model

**Priority:** the critical control is *who can read a password*. Who can *set* a password is secondary: the
Credential App may set any user's secret, but can never read one. The app refuses to start in local dev mode
(`NCM_DEV_MODE`, a fixed test identity) when it runs inside Databricks Apps.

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
- **Catalogs are bound to approved workspaces.** The secrets catalog and every user catalog are `ISOLATED` and
  reachable only from the workspaces in `catalog_workspace_ids`, not from other workspaces attached to the same
  metastore (for example development workspaces with weaker controls).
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

## Residual risks controlled by the deploying organisation

This repository is a template. The risks below cannot be removed by its code, or depend on per-environment
configuration that does not belong in a public repo. Each deployment must control them itself.

### The platform SP can act as any user

Lakehouse Federation logs in to the source with the password the connection references, and the connection owner
must hold `READ SECRET` on it. The platform SP owns every per-user connection, so whoever controls its credential
can query any source as any user, or read the passwords through Unity Catalog. This is inherent to per-user
connections in Unity Catalog: removing value reads from its Key Vault role would not take that capability away.
A login on the source database therefore shows *which account* was used, not proof that the named person acted.

Controls for your environment:

- Run the users stack only from your CI, with an OIDC federated credential for the platform SP (no client
  secret), on runners inside your network. Limit who can change the pipeline or trigger it.
- Activate the platform SP's privileged roles just in time (Entra PIM or equivalent) where your tooling allows it.
- Alert on any Key Vault `SecretGet` by an identity other than the access connector, and on schema or connection
  creation in the secrets catalog (`system.access.audit`). Correlate the source databases' login records with
  `system.access.audit` and query history to detect logins that no user query explains.

### Workspace admins are inside the trust boundary

A workspace admin, human or service principal, can change the Credential App code and capture typed passwords,
and can manage the secret scope that holds the writer SP's client secret. Treat every workspace admin as able to
read passwords. Keep the group small and audited.

`platform_sp_workspace_admin` exists for workspaces whose users group is workspace-local, where the narrower
*Group manager* role cannot be granted. Prefer an account group with the platform SP as Group manager (see
prerequisites), and leave the variable `false`.

### Source definitions and the user mapping are access-control decisions

`config/sources.yaml` and `config/user_mapping.yaml` are per-environment configuration, so this public repo
ignores them in git and does not validate their content. They decide where every user's password is sent (the
source `host`) and which database account each person gets. Keep them in a private repository with a protected
branch and four-eyes approval on every change, and check in review that:

- every host and port is an approved endpoint of that source;
- no two people map to the same database account on a source;
- no privileged, administrative or technical account is mapped (for example `SYS` or DBA roles).

Where possible, generate the mapping from your identity-governance (joiner-mover-leaver) system rather than
editing it by hand.

### Encryption in transit is a per-source setting

The users stack passes each source's `connection_options` to Unity Catalog unchanged and does not check them.
Configure every source to encrypt traffic and verify the server's identity, using that connector's options. For
example, Oracle encrypts with Native Network Encryption by default, which does not authenticate the server:
use `encryption_protocol` TLS with the server certificate. Check the Lakehouse Federation documentation of each
connector, and verify the setting at onboarding.

### Key Vault network exposure

The project creates the vaults but not their network: private endpoints and DNS are yours (see prerequisites).
Several components reach the vault data plane, and each path must fit your network policy:

- the users-stack runner (placeholders), Unity Catalog (password reads at query time) and the Credential App
  (writes): use private connectivity where your Databricks setup supports it;
- the notifier Logic App (Consumption), which has no private networking. Allowing its outbound IPs opens the
  vaults to IP ranges shared by every Azure customer in the region. Where that is not acceptable, replace it with
  Logic App Standard on a virtual network with private endpoints, or remove `module "notifier"` from
  `stacks/platform` (users then get the app link from you instead of by email).

The vault firewall also lets Azure trusted services through (`bypass = "AzureServices"` in
`modules/source_vault/main.tf`); they still need a Key Vault role to read anything. If your policy forbids the
bypass, set it to `None` and test that every path above still works.

### Design decision: welcome email with the app link

The welcome email deliberately keeps the link to the Credential App and asks the user to set their password
there. It contains only the app's address (the `app_url` platform output): the same URL for every user, with no
token, code or pre-signed parameter. Opening it goes through the normal Databricks sign-in, and the app
identifies the person only from that sign-in, so a forwarded or forged email cannot sign anyone in.

The residual risk is phishing: a copy of this email could link to a lookalike page that collects passwords, and a
legitimate "enter your password here" email makes such copies look normal. This risk was considered and accepted
in favour of a direct onboarding message. Reduce it in your environment: send from your own verified domain (see
deployment), tell users the app's address in onboarding material and that it is also on the workspace's Apps
page, and include the email in awareness training.

The notifier only calls the vaults this project created: an event naming any other vault is ignored before any
Key Vault request.
