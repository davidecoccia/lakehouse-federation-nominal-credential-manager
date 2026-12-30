# Nominal Credential Manager for Lakehouse Federation — Design

- **Date:** 2026-12-28
- **Status:** Approved (group source updated 2026-12-28: Databricks synced group instead of Microsoft Graph)
- **Audience:** public repository; customers deploy it in their own Azure + Azure Databricks environment

## 1. Goal

Let each person query on-prem / external databases (Oracle, Teradata, or any Lakehouse Federation source that
authenticates with user + password) through Unity Catalog **with their own named database account**, so that
sessions and audit on the source database stay per person, while:

- the password lives **only** in Azure Key Vault and is exposed to Unity Catalog as an **external (Key Vault-backed)
  Unity Catalog secret** ([docs](https://learn.microsoft.com/en-us/azure/databricks/security/secrets/external-secrets));
- **nobody** can read a password from Databricks — not the user, not other users;
- the user updates their own password through a small self-service page, the way they do today in their
  previous tool's identity manager;
- the user gets an email with the app link when onboarded (no expiry reminders: password expiry is owned by
  the source or the directory, see §10);
- per-user objects are created and removed automatically with Terraform.

**Security priority (agreed):** the critical control is *who can read a password*. Who can *set* a password is
secondary: the self-service app may set any user's secret, but must never be able to read one.

### Success criteria

1. A user in the Entra group with a mapping entry gets a working foreign catalog on each mapped source after one
   `terraform apply` of the users stack, and can query it once they have set their password in the app.
2. No human and no Databricks principal other than the platform SP (connection owner, inherent) can read a password.
3. Real passwords never appear in Terraform state, logs, or the app's responses.
4. Rotating the password in the app makes the connection work again on the next credential refresh, with no
   Terraform run.
5. Users receive a welcome email with a link to the app when they are onboarded.
6. Removing a user from the group or the mapping and re-applying removes all of their objects.

### Non-goals

- Changing the password on the source database (the user does that, as today).
- A "test connection" button in the app (possible later add-on).
- Networking: private endpoints, DNS, and connectivity from Databricks compute to the sources are prerequisites.
- Databricks-managed Unity Catalog secrets: every password is a Key Vault-backed external secret.

## 2. Concepts

- **Source:** one external database system (e.g. `oracle_dwh`, `teradata_edw`). Defined once in
  `config/sources.yaml`: `connection_type`, host, port, extra connection options, foreign catalog options.
- **User unit:** for one user on one source, exactly **one secret + one connection + one catalog** (plus grants).
  A user mapped to two sources has two units.
- **Mapping:** `config/user_mapping.yaml`, per source: `databricks_username → db_username`. Maintained by the
  platform team. The DB username is never chosen by the end user.

A user gets a unit for a source if and only if they are **in the users group** (an Entra group synced to the
Databricks account) *and* **have a mapping entry** for
that source. Users matching only one condition are skipped and reported in Terraform outputs
(`unmapped_users`, `mapped_but_not_in_group`).

## 3. Architecture

```mermaid
flowchart LR
  U[User<br/>Entra SSO] -->|1. set password| APP[Credential App<br/>Databricks App]
  APP -->|2. setSecret, no read<br/>writer SP| KV[(Key Vault<br/>one per source)]
  KV -->|3. runtime read<br/>read-only service credential| SS[UC secret schema<br/>Key Vault-backed]
  SS -->|4. secrets/... reference| CONN[Connection per user<br/>owner: platform SP]
  U -->|5. query| CAT[Catalog per user]
  CAT --> CONN
  CONN -->|6. named DB login| DB[(Source DB)]
  KV -->|SecretNewVersionCreated<br/>placeholder| EG[Event Grid] --> LA[Logic App] -->|welcome email via ACS| U
  KV -->|diagnostic logs| SEN[Log Analytics / Sentinel]
  AUD[system.access.audit / Databricks diagnostic logs] --> SEN
  TF[Terraform users stack] -->|create / remove| CONN
  TF --> CAT
  TF -->|placeholder| KV
```

### 3.1 Platform stack (applied rarely, by an admin)

Per source:
- Azure Key Vault (RBAC authorization mode), diagnostic settings → customer Log Analytics workspace.
- Access Connector managed identity with **Key Vault Secrets User** (get/list) on that vault, registered as a
  Unity Catalog **service credential**.
- Unity Catalog connection of type `AZURE_KEY_VAULT` using that credential.
- A Unity Catalog schema **backed by** that connection (external secrets). Owned by the platform SP.

Shared:
- **Platform SP** (Entra app registration + Databricks account service principal), with optional federated
  credential (OIDC) for CI so that no long-lived secret is needed.
- **Credential App** (Section 5) and its **writer SP**.
- **Notifier**: one Event Grid system topic per vault, subscribed to a Logic App; Azure Communication
  Services Email (Azure-managed domain by default, customer-verified domain optional).
- Databricks workspace diagnostic settings (Unity Catalog / accounts categories) → the same Log Analytics workspace.

### 3.2 Users stack (applied on every group / mapping change, running as the platform SP)

Reads the members of the users group from the **Databricks account group** synced from Entra (SCIM provisioning
or automatic identity management), through the `databricks` provider — no Microsoft Graph permission is needed —
plus `config/sources.yaml` and `config/user_mapping.yaml`, computes the set
of units, and instantiates `modules/user_unit` per unit. Writes the **units manifest** (Section 4.3).

The two stacks do not share state; they are linked through `config/` and data-source lookups by name.

## 4. Identities, naming, lifecycle

### 4.1 Identities (least privilege)

| Identity | Allowed | Not allowed |
|---|---|---|
| Admin (platform stack) | Azure role assignments on the resource group; Databricks account + metastore admin; create Entra app registrations | Not used day to day |
| **Platform SP** (users stack) | Owner of secret schemas, connections, catalogs; `CREATE CONNECTION`, `CREATE CATALOG` on the metastore; **Key Vault Secrets Officer** on each vault (create placeholders, delete on offboarding; Terraform refresh needs get); reads group members through the Databricks workspace API | Use its credential for anything but Terraform runs |
| Access Connector MI (service credential) | Key Vault get/list (UC runtime reads) | Any write |
| **Writer SP** (Credential App) | Custom Key Vault role: `secrets/setSecret/action` + `secrets/readMetadata/action` on the vaults | get (value), list, delete |
| Logic App MI | Custom Key Vault role: `secrets/readMetadata/action`; send email via ACS | Read values |
| End users (Entra group) | `CAN_USE` on the app; on their own catalog: `USE CATALOG`, `USE SCHEMA`, `SELECT` (configurable) | Any privilege on any secret; `BROWSE` or anything on other users' catalogs |

**Trust boundary, stated in the README:** the platform SP is the most sensitive identity. As connection owner it
must hold `READ SECRET` (Unity Catalog requirement), so it can technically read passwords through Unity Catalog;
for the same reason, granting it Key Vault get (needed by Terraform) adds no new capability.
Its credential must be protected (prefer OIDC federation from CI; no human use).

### 4.2 Naming (templates configurable; these are defaults)

| Object | Default | Reason |
|---|---|---|
| Key Vault secret = UC external secret | `u-<first 40 hex chars of sha256(lower(databricks_username))>` | Opaque, no personal data in the name; valid in both Key Vault and UC; computed identically by Terraform and the app |
| Connection | `fed_<source>_<user_slug>_<hash6>` | Human-findable; `hash6` (from the same sha256) avoids slug collisions |
| Catalog | `fed_<source>_<user_slug>_<hash6>` | Same |
| Secret tags | `owner=<databricks_username>`, `source=<source>`, `status=placeholder\|active`, `managed-by=nominal-credential-manager` | Read by the Logic App and the app via metadata only |

`user_slug` = local part of the username, lower-cased, non-alphanumerics replaced by `_`, truncated.

### 4.3 Lifecycle

1. **Onboarding (users stack apply), in order:**
   1. Create the placeholder secret in the source vault with `modules/user_unit/placeholder.sh` (a
      `terraform_data` create/destroy provisioner using the Azure CLI): random value, no expiry,
      `status=placeholder`. The script never reads a secret value, so Terraform never fetches a real password —
      not into state, not into logs. (Updated 2026-12-28: `azurerm_key_vault_secret` with `value_wo` kept values
      out of state but read every current password on each refresh, which `TF_LOG=DEBUG` would print.) An
      existing secret is never overwritten; a soft-deleted one is recovered, its old versions disabled, and a new
      placeholder version added. **Real passwords must never enter Terraform state or logs.**
   2. Ensure Unity Catalog has imported the secret: a `data "databricks_secret_uc"` lookup by full name (reading
      by name works before the asynchronous import lists it, and returns metadata only) gates the connection.
   3. Create the connection: source options, `user = <db_username>`,
      `password = {{secrets/<catalog>.<schema>.<secret_name>}}`, owner = platform SP.
   4. Create the foreign catalog on that connection (optional workspace binding), owner = platform SP.
   5. Grant the user the configured privileges on the catalog.
   6. Update the **units manifest**: a JSON file (`username → [{source, secret_name, catalog}]`, no secrets) in a
      Unity Catalog volume created by the platform stack, readable only by the app's service principal
      (`READ_VOLUME` granted through the app's resources).
2. **First password and every rotation (Credential App):** the user first changes the password on the source
   database, then sets it in the app. The app calls `setSecret` with `status=active` tags and no expiry. Compute
   started after the change uses the new value; running compute keeps the old one until it restarts.
3. **Welcome email:** each placeholder version written at onboarding fires `SecretNewVersionCreated`. Event Grid →
   Logic App, which reads the version's tags and, **only for `status=placeholder`** and an `owner` that is an
   email address, emails the owner via ACS with the app URL.
4. **DB username change in the mapping:** connection updated in place; secret untouched.
5. **Offboarding** (removed from group or mapping, then apply): grants → catalog → connection → secret deleted.
   Key Vault soft-delete / purge protection follow the customer's vault policy.

## 5. Credential App

- **Stack:** Databricks App, Python 3.11, FastAPI + Jinja2 + uvicorn; one server-rendered page; no JS framework.
  UI strings in a single file (English default) for easy translation.
- **Who is the user:** taken from the `X-Forwarded-Email` header (lower-cased) set by the Apps proxy after
  workspace SSO; the header name is configurable (`X-Forwarded-Preferred-Username` is the alternative) for tenants
  where email and Databricks username differ. Missing header → request rejected. Local dev mode only behind an
  explicit env var.
- **Who can open it:** `CAN_USE` granted to the Entra group only.
- **Key Vault access:** as the **writer SP** (setSecret + readMetadata). Its client credential is stored in a
  workspace secret scope readable only by the app's service principal and injected through app resources.
  (Workload identity federation from Databricks Apps to Entra is not relied upon; it can replace the client
  secret later.)
- **Endpoints:**
  - `GET /` — reads the manifest, shows only the caller's sources with status from metadata
    (`Not set` / `Set on <date>` / `Status unavailable`). No units → message pointing to the platform team.
    Server-rendered, no JavaScript, styled with the Databricks design system's light-theme values.
  - `POST /sources/{source}/password` — CSRF check; source must be in the caller's manifest entry (otherwise 404,
    so sources are not enumerable); password entered twice, non-empty, ≤ max length; then `setSecret` on the
    caller's secret name with tags. The password is never echoed, logged or stored.
  - `GET /healthz`.
- **Hardening:** `Cache-Control: no-store`; request bodies never logged; small in-memory per-user write limit;
  one structured audit log line per write (`user, source, secret_name, result`, never the value), since Key Vault
  logs only show the writer SP.
- **Errors:** Key Vault 403 → "configuration problem, contact the platform team" (detail logged); network error or
  timeout → one retry, then a friendly error.

## 6. Repository layout

```
config/
  sources.yaml
  user_mapping.yaml
modules/
  source_vault/      # Key Vault, access connector, service credential, UC Key Vault connection, backed schema, diagnostics
  credential_app/    # writer SP, custom role, secret scope, databricks_app, CAN_USE
  notifier/          # Event Grid system topics, Logic App (workflow JSON in repo), ACS Email
  user_unit/         # placeholder, UC import, connection, catalog, grants, offboarding delete
stacks/
  platform/
  users/
app/                 # Credential App + app.yaml
tests/
  vectors/secret_names.json
  e2e/               # functional tests against a deployed sandbox
  e2e/fixture/       # Terraform for the throwaway test source database
docs/                # prerequisites, deployment, operations, security, troubleshooting
```

## 7. Testing — lean unit tests, few end-to-end functional tests

**Principle (agreed):** keep unit tests to the minimum; confidence comes from a small set of end-to-end functional
tests against a real deployment.

### 7.1 Unit tests (only these)

1. **Secret-name parity:** `tests/vectors/secret_names.json` checked by one pytest test and one `terraform test`
   (pure module, no providers), so the app and Terraform always derive the same names.
2. **Unit selection:** one `terraform test` (pure module, no providers) for group ∩ mapping and the two "skipped" outputs.
3. **App ownership rule:** one pytest test proving a caller cannot write a source that is not in their manifest
   entry, even with a crafted POST.

Plus static checks: `terraform fmt/validate`, `tflint`, `ruff`, and **gitleaks** (public repo). No other unit tests.

### 7.2 End-to-end functional tests (`tests/e2e`, pytest)

Run from an operator machine against a sandbox deployed with both stacks, using a throwaway **Azure Database for
PostgreSQL** fixture (cheap, user/password, proves the generic connector path) with two DB roles, and two test
users A and B (two Databricks CLI profiles). Not run in CI.

| # | Scenario | Checks |
|---|---|---|
| E1 | Onboarding | Units exist for A and B; secret is `status=placeholder`; A sees only A's catalog |
| E2 | First password | A sets the password via the app → query on A's catalog succeeds; secret has `status=active`; users-stack `terraform plan` shows no changes; **the password string does not appear in either state file** |
| E3 | Rotation | Change A's DB password and update it in the app → query succeeds after a warehouse restart |
| E4 | Isolation | B's POST for A's source → 404; B cannot query A's catalog; B cannot read A's secret through the UC API |
| E5 | Offboarding, re-onboarding, welcome email | Remove A from the mapping, apply → A's catalog, connection and secret are gone; app shows no sources for A; restore and apply → new placeholder and a Logic App run that sent the welcome email |

CI (GitHub Actions) runs only the static checks and unit tests; it never deploys.

## 8. Prerequisites (customer-provided, assumed secure)

- Azure networking in place: Key Vault private endpoints and DNS; connectivity from Databricks compute (serverless
  NCC or VNet-injected workspace) to each source.
- Azure Databricks Premium workspace with Unity Catalog; Unity Catalog secrets with Key Vault backing, Databricks
  Apps and the Lakehouse Federation connector for each source available in the region (Teradata: DBR 16.1+ or
  pro/serverless SQL warehouse, TD2 authentication only).
- The Entra group synced to the Databricks account (SCIM or automatic identity management) and assigned to the
  workspace. Group membership is read from Databricks, so changes in Entra reach the users stack after the sync.
- Log Analytics workspace with Microsoft Sentinel enabled.
- Tools: Terraform ≥ 1.11 (write-only arguments, ephemeral resources); providers `azurerm` ≥ 4.x with `value_wo`, `azuread`, `databricks` (with `secret_storage` on schemas), `random`; Databricks CLI; Python 3.11.
- Admin rights for the platform stack (see Section 4.1).

## 9. Limits (documented in the README)

- Up to 1,000 secrets per Unity Catalog schema → up to 1,000 users per source.
- Up to 10,000 secrets per metastore → users × sources ≤ 10,000 (minus other secrets in the metastore).
- Every runtime read goes to Key Vault (latency, Key Vault transaction cost).
- Unity Catalog imports new external secrets asynchronously.

## 10. Resolved open points (2026-12-28)

1. **Provider support:** native. `databricks_schema.secret_storage { storage_type = "STORAGE_TYPE_EXTERNAL",
   connection_name }` backs a schema with an `AZURE_KEY_VAULT` connection (`options = { vault_name, credential }`);
   `databricks_credential { purpose = "SERVICE", azure_managed_identity {...} }` is the service credential;
   `databricks_connection` options accept `{{secrets/...}}`; `databricks_app` supports `source_code_path` and
   `secret` / `uc_securable` (VOLUME) resources.
2. **Import before connection:** gate with `data "databricks_secret_uc"` (lookup by name, metadata only). E1 verifies.
3. **Placeholders:** `azurerm_key_vault_secret.value_wo` (write-only, never in state) replaces the control-plane
   approach; offboarding deletes natively. E2 verifies the state contains no password.
4. **No expiry in Key Vault (decided 2026-12-29):** password expiry is owned by the source or the directory (for
   example Entra prompting the user), so secrets carry no `exp` and the project sends no reminders on a clock of
   its own. Users update the app after changing the password on the source.
5. **Identity header:** `X-Forwarded-Email` (configurable; `X-Forwarded-Preferred-Username` alternative).
   Workload identity federation for Apps is not relied upon.
6. **`USE CONNECTION`:** not needed to query a foreign catalog on serverless / standard access mode; catalog
   privileges suffice. On dedicated (single-user) compute the caller must own the connection, so the README states
   that users must query from serverless or standard access mode compute.
7. **Self-service only (decided 2026-12-30):** the only credential flow is the person setting their own database
   password in the Credential App; there are no per-source credential modes. Sources must use database-local
   accounts whose password is independent of the corporate directory. PAM-managed Databricks-only accounts are
   documented as an alternative in `docs/security.md`, not implemented; proxy authentication is rejected because
   it is not per-person login.
