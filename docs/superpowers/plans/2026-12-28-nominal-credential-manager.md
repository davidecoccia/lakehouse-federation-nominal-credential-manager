# Nominal Credential Manager Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A public, deployable reference implementation that gives each user a Unity Catalog foreign catalog on each
mapped source, authenticated with their own named DB account whose password lives only in Azure Key Vault (as an
external UC secret), plus a self-service Databricks App to set it and email reminders before expiry.

**Architecture:** Two Terraform root stacks. `stacks/platform` (rarely applied, by an admin) builds per-source Key
Vaults, Key Vault-backed UC secret schemas, the Credential App, and the expiry notifier. `stacks/users` (applied on
every group/mapping change, as the platform SP) creates one *user unit* (placeholder secret + connection + catalog +
grants) per user per source and writes a units manifest the app reads. The app is a small FastAPI Databricks App
that can only *set* secrets and read their metadata.

**Tech Stack:** Terraform ≥ 1.11 (`azurerm` 4.x, `azuread` 3.x, `databricks`, `random`, `time`), Python 3.11
(FastAPI, Jinja2, uvicorn, azure-identity, azure-keyvault-secrets, databricks-sdk), uv, pytest, ruff, tflint,
gitleaks, GitHub Actions, Azure Logic Apps, Event Grid, Azure Communication Services Email.

**Spec:** `docs/superpowers/specs/2026-12-28-nominal-credential-manager-design.md`

## Global Constraints

- Public repo: **no customer names** anywhere (code, examples, docs, commit messages). Examples use `contoso.com`.
- **Real passwords must never enter Terraform state, logs, or HTTP responses.**
- Every password is a **Key Vault-backed external UC secret**; no Databricks-managed UC secrets.
- Writer SP: Key Vault data actions `Microsoft.KeyVault/vaults/secrets/setSecret/action` and
  `Microsoft.KeyVault/vaults/secrets/readMetadata/action` only. Logic App MI: `readMetadata` only.
- Secret name: `u-` + first 40 hex chars of `sha256(lower(trim(username)))`.
- Object (connection and catalog) name: `<prefix>_<source>_<user_slug>_<hash6>`, prefix default `fed`;
  `user_slug` = local part, lower-cased, `[^a-z0-9]+` → `_`, trim `_`, first 30 chars, trim `_`, empty → `user`.
- Secret tags: `owner`, `source`, `status` (`placeholder` | `active`), `managed-by = nominal-credential-manager`.
- Source names match `^[a-z][a-z0-9_]{0,30}$`.
- Terraform `required_version = ">= 1.11"`; Python `>= 3.11`.
- **Lean tests:** exactly three unit tests (naming parity, unit selection, app ownership rule) plus six e2e
  scenarios (E1–E6). Do not add other unit tests.
- Commit messages end with the trailer `Co-authored-by: Isaac <no-reply@databricks.com>`.

## Review Focus

1. **Identity header ≠ Databricks username** (e.g. email differs from UPN) → the user must see "no sources", never
   write someone else's secret. Pinned by E1 (user A sees their own source on the page in the real environment).
2. **Passwords with spaces / non-ASCII characters** → stored exactly as typed (no trimming, no normalization).
   Pinned by E3 (rotation uses `Rot ä#2026! ` with a trailing space and the query succeeds).
3. **Re-onboarding after offboarding** (soft-deleted secret with the same name still in the vault) → apply
   succeeds and the user is back to a placeholder, not their old password. Pinned by E6.
4. **Mismatched confirmation / empty password** → 400, Key Vault untouched. Pinned by E2 (first step).
5. **Events for secrets the app does not manage** (placeholders, foreign secrets in the vault) → no email and no
   failed Logic App run. Pinned by E5 (placeholder with an expiry produces a run with `Send_email` skipped).

---

## File Structure

```
.gitignore
README.md
.github/workflows/ci.yml
.tflint.hcl
config/
  sources.example.yaml          # source definitions (copied to sources.yaml by the customer)
  user_mapping.example.yaml     # per-source username -> db_username
modules/
  naming/                       # pure: usernames -> {secret_name, user_slug, hash6}
    main.tf
    tests/parity.tftest.hcl     # UNIT TEST 1 (Terraform side)
  unit_selection/               # pure: group ∩ mapping -> units + "skipped" lists
    main.tf
    tests/selection.tftest.hcl  # UNIT TEST 2
  source_vault/                 # per source: KV, access connector, service credential, KV connection, backed schema
    main.tf variables.tf outputs.tf versions.tf
  expiry_notifier/              # ACS Email, Logic App (workflow.json), Event Grid per vault
    main.tf variables.tf outputs.tf versions.tf workflow.json
  credential_app/               # writer SP, secret scope, code upload, databricks_app, CAN_USE
    main.tf variables.tf outputs.tf versions.tf
  user_unit/                    # placeholder secret, UC import gate, connection, catalog, grants
    main.tf variables.tf outputs.tf versions.tf
stacks/
  platform/  main.tf variables.tf outputs.tf versions.tf terraform.tfvars.example
  users/     main.tf variables.tf outputs.tf versions.tf terraform.tfvars.example
app/
  pyproject.toml requirements.txt app.yaml
  credential_app/ __init__.py naming.py config.py manifest.py vault.py strings.py web.py main.py
  credential_app/templates/index.html
  tests/test_naming_parity.py   # UNIT TEST 1 (Python side)
  tests/test_ownership.py       # UNIT TEST 3
tests/
  vectors/secret_names.json
  e2e/ pyproject.toml README.md conftest.py helpers.py test_e2e.py
  e2e/config.example/ sources.yaml user_mapping.yaml
  e2e/fixture/ main.tf outputs.tf
docs/ prerequisites.md deployment.md operations.md security.md troubleshooting.md
```

---

### Task 1: Repo scaffolding + naming (Python and Terraform) with the parity test

**Files:**
- Create: `.gitignore`, `tests/vectors/secret_names.json`, `modules/naming/main.tf`,
  `modules/naming/tests/parity.tftest.hcl`, `app/pyproject.toml`, `app/credential_app/__init__.py`,
  `app/credential_app/naming.py`, `app/tests/test_naming_parity.py`

**Interfaces:**
- Produces (Python): `credential_app.naming.derive(username: str) -> Names` where
  `Names(secret_name: str, user_slug: str, hash6: str)` (frozen dataclass), and
  `credential_app.naming.object_name(prefix: str, source: str, names: Names) -> str`.
- Produces (Terraform): module `modules/naming`, input `usernames: list(string)`, output
  `names: map(object({secret_name, user_slug, hash6}))` keyed by the username exactly as passed in.

- [ ] **Step 1: Create `.gitignore`**

```gitignore
.terraform/
.terraform.lock.hcl
*.tfstate
*.tfstate.*
*.tfvars
!*.tfvars.example
crash.log
__pycache__/
.venv/
.pytest_cache/
.ruff_cache/
.isaac/
config/sources.yaml
config/user_mapping.yaml
tests/e2e/config/
```

- [ ] **Step 2: Write the shared vectors `tests/vectors/secret_names.json`**

```json
[
  {"username": "mario.rossi@contoso.com", "secret_name": "u-bbd2ab6e8706b225fc38fd58836940f4fe1ce042", "user_slug": "mario_rossi", "hash6": "bbd2ab"},
  {"username": "Mario.Rossi@Contoso.com", "secret_name": "u-bbd2ab6e8706b225fc38fd58836940f4fe1ce042", "user_slug": "mario_rossi", "hash6": "bbd2ab"},
  {"username": "anna-maria.de_luca+test@contoso.com", "secret_name": "u-18118b3d2e6c74a1e12842f8e89787734c851c36", "user_slug": "anna_maria_de_luca_test", "hash6": "18118b"},
  {"username": "x@contoso.com", "secret_name": "u-0941aac66f78ab52fa68d545a641e0898e8e89e8", "user_slug": "x", "hash6": "0941aa"},
  {"username": "___@contoso.com", "secret_name": "u-548c095bc7cd71ceafb9988a3b9f665c9c93096c", "user_slug": "user", "hash6": "548c09"},
  {"username": "averyveryverylonglocalpartthatexceedsthirtychars@contoso.com", "secret_name": "u-cc47e07ea50949f3586d88831a6ba1ad34a3b676", "user_slug": "averyveryverylonglocalpartthat", "hash6": "cc47e0"}
]
```

- [ ] **Step 3: Write the failing Python parity test `app/tests/test_naming_parity.py`**

```python
import json
from pathlib import Path

from credential_app.naming import derive

VECTORS = Path(__file__).resolve().parents[2] / "tests" / "vectors" / "secret_names.json"


def test_naming_matches_shared_vectors():
    vectors = json.loads(VECTORS.read_text())
    assert vectors, "vectors file is empty"
    for v in vectors:
        n = derive(v["username"])
        assert (n.secret_name, n.user_slug, n.hash6) == (v["secret_name"], v["user_slug"], v["hash6"]), v["username"]
```

- [ ] **Step 4: Create `app/pyproject.toml` and `app/credential_app/__init__.py` (empty)**

```toml
[project]
name = "credential-app"
version = "0.1.0"
requires-python = ">=3.11"
dependencies = [
  "fastapi>=0.115",
  "uvicorn>=0.30",
  "jinja2>=3.1",
  "python-multipart>=0.0.9",
  "azure-identity>=1.17",
  "azure-keyvault-secrets>=4.8",
  "databricks-sdk>=0.40",
]

[dependency-groups]
dev = ["pytest>=8", "httpx>=0.27", "ruff>=0.6"]

[tool.uv]
package = false

[tool.pytest.ini_options]
testpaths = ["tests"]
pythonpath = ["."]

[tool.ruff]
line-length = 110
target-version = "py311"
```

- [ ] **Step 5: Run the test to verify it fails**

Run: `cd app && uv run --python 3.11 pytest tests/test_naming_parity.py -v`
Expected: FAIL with `ModuleNotFoundError: No module named 'credential_app.naming'`

- [ ] **Step 6: Implement `app/credential_app/naming.py`**

```python
"""Name derivation shared with Terraform (modules/naming). Keep both in sync via tests/vectors."""

import hashlib
import re
from dataclasses import dataclass


@dataclass(frozen=True)
class Names:
    secret_name: str
    user_slug: str
    hash6: str


def derive(username: str) -> Names:
    normalized = username.strip().lower()
    digest = hashlib.sha256(normalized.encode("utf-8")).hexdigest()
    slug = re.sub(r"[^a-z0-9]+", "_", normalized.split("@")[0]).strip("_")[:30].strip("_") or "user"
    return Names(secret_name=f"u-{digest[:40]}", user_slug=slug, hash6=digest[:6])


def object_name(prefix: str, source: str, names: Names) -> str:
    return f"{prefix}_{source}_{names.user_slug}_{names.hash6}"
```

- [ ] **Step 7: Run the test to verify it passes**

Run: `cd app && uv run --python 3.11 pytest tests/test_naming_parity.py -v`
Expected: PASS

- [ ] **Step 8: Write the Terraform parity test `modules/naming/tests/parity.tftest.hcl`**

```hcl
variables {
  usernames = [
    "mario.rossi@contoso.com",
    "Mario.Rossi@Contoso.com",
    "anna-maria.de_luca+test@contoso.com",
    "x@contoso.com",
    "___@contoso.com",
    "averyveryverylonglocalpartthatexceedsthirtychars@contoso.com",
  ]
}

run "matches_shared_vectors" {
  command = plan

  assert {
    condition     = length(output.names) == length(jsondecode(file("../../tests/vectors/secret_names.json")))
    error_message = "Every vector username must be passed to the module."
  }

  assert {
    condition = alltrue([
      for v in jsondecode(file("../../tests/vectors/secret_names.json")) :
      output.names[v.username].secret_name == v.secret_name &&
      output.names[v.username].user_slug == v.user_slug &&
      output.names[v.username].hash6 == v.hash6
    ])
    error_message = "Terraform naming diverges from tests/vectors/secret_names.json."
  }
}
```

- [ ] **Step 9: Run it to verify it fails**

Run: `terraform -chdir=modules/naming init -backend=false && terraform -chdir=modules/naming test`
Expected: FAIL (no configuration / `output.names` not declared)

- [ ] **Step 10: Implement `modules/naming/main.tf`**

```hcl
terraform {
  required_version = ">= 1.11"
}

variable "usernames" {
  description = "Databricks usernames (any case). Output is keyed by the value exactly as passed in."
  type        = list(string)
}

locals {
  normalized = { for u in var.usernames : u => lower(trimspace(u)) }
  digest     = { for u, n in local.normalized : u => sha256(n) }
  slug_raw = {
    for u, n in local.normalized :
    u => trim(substr(trim(replace(split("@", n)[0], "/[^a-z0-9]+/", "_"), "_"), 0, 30), "_")
  }
}

output "names" {
  value = {
    for u in var.usernames : u => {
      secret_name = "u-${substr(local.digest[u], 0, 40)}"
      user_slug   = local.slug_raw[u] == "" ? "user" : local.slug_raw[u]
      hash6       = substr(local.digest[u], 0, 6)
    }
  }
}
```

- [ ] **Step 11: Run it to verify it passes**

Run: `terraform -chdir=modules/naming init -backend=false && terraform -chdir=modules/naming test`
Expected: `1 passed, 0 failed`

- [ ] **Step 12: Commit**

```bash
git add .gitignore tests/vectors app/pyproject.toml app/credential_app/__init__.py app/credential_app/naming.py app/tests/test_naming_parity.py modules/naming
git commit -m "feat: shared secret and object naming for app and Terraform

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 2: Unit selection module with its test

**Files:**
- Create: `modules/unit_selection/main.tf`, `modules/unit_selection/tests/selection.tftest.hcl`

**Interfaces:**
- Consumes: `modules/naming` (`names[username].{secret_name,user_slug,hash6}`).
- Produces: module `modules/unit_selection` with inputs `source_names: list(string)`,
  `group_usernames: list(string)`, `user_mapping: map(map(string))` (source → username → db_username),
  `object_prefix: string = "fed"`; outputs:
  - `units: map(object({source, username, db_username, secret_name, object_name}))` keyed `"<source>/<username>"`
    (username lower-cased),
  - `unmapped_users: list(string)` (in group, no mapping in any source),
  - `mapped_but_not_in_group: list(string)` (`"<source>/<username>"`).

- [ ] **Step 1: Write the failing test `modules/unit_selection/tests/selection.tftest.hcl`**

```hcl
run "selects_group_members_with_a_mapping" {
  command = plan

  variables {
    source_names    = ["pg_main", "pg_extra"]
    group_usernames = ["Alice@Contoso.com", "bob@contoso.com", "carol@contoso.com"]
    user_mapping = {
      pg_main  = { "alice@contoso.com" = "alice_db", "bob@contoso.com" = "bob_db", "dave@contoso.com" = "dave_db" }
      pg_extra = { "ALICE@contoso.com" = "alice_db" }
    }
  }

  assert {
    condition = toset(keys(output.units)) == toset([
      "pg_main/alice@contoso.com", "pg_main/bob@contoso.com", "pg_extra/alice@contoso.com",
    ])
    error_message = "Units must be exactly group members that have a mapping, per source."
  }

  assert {
    condition = output.units["pg_main/alice@contoso.com"].object_name == "fed_pg_main_alice_7c33b2" && output.units["pg_main/alice@contoso.com"].secret_name == "u-7c33b2e6eb98134873600fcd9d4c0d202ede269f" && output.units["pg_main/alice@contoso.com"].db_username == "alice_db"
    error_message = "Unit attributes must follow the naming rules."
  }

  assert {
    condition     = output.unmapped_users == ["carol@contoso.com"]
    error_message = "Group members without any mapping must be reported."
  }

  assert {
    condition     = output.mapped_but_not_in_group == ["pg_main/dave@contoso.com"]
    error_message = "Mapped users outside the group must be reported."
  }
}

run "rejects_unknown_source" {
  command = plan

  variables {
    source_names    = ["pg_main"]
    group_usernames = []
    user_mapping    = { nope = { "a@contoso.com" = "a" } }
  }

  expect_failures = [var.user_mapping]
}
```

- [ ] **Step 2: Run it to verify it fails**

Run: `terraform -chdir=modules/unit_selection init -backend=false && terraform -chdir=modules/unit_selection test`
Expected: FAIL (no configuration)

- [ ] **Step 3: Implement `modules/unit_selection/main.tf`**

```hcl
terraform {
  required_version = ">= 1.11"
}

variable "source_names" {
  type = list(string)
}

variable "group_usernames" {
  description = "Usernames of the Entra group members (any case)."
  type        = list(string)
}

variable "user_mapping" {
  description = "Per source: databricks username => DB username."
  type        = map(map(string))

  validation {
    condition     = alltrue([for s in keys(var.user_mapping) : contains(var.source_names, s)])
    error_message = "user_mapping references a source that is not defined in sources.yaml."
  }
}

variable "object_prefix" {
  type    = string
  default = "fed"
}

locals {
  group = toset([for u in var.group_usernames : lower(trimspace(u))])
  pairs = flatten([
    for s, users in var.user_mapping : [
      for u, db in users : { source = s, username = lower(trimspace(u)), db_username = db }
    ]
  ])
  mapped_usernames = distinct([for p in local.pairs : p.username])
}

module "naming" {
  source    = "../naming"
  usernames = local.mapped_usernames
}

locals {
  units = {
    for p in local.pairs : "${p.source}/${p.username}" => merge(p, {
      secret_name = module.naming.names[p.username].secret_name
      object_name = "${var.object_prefix}_${p.source}_${module.naming.names[p.username].user_slug}_${module.naming.names[p.username].hash6}"
    }) if contains(local.group, p.username)
  }
}

output "units" {
  value = local.units
}

output "unmapped_users" {
  value = sort([for u in local.group : u if !contains(local.mapped_usernames, u)])
}

output "mapped_but_not_in_group" {
  value = sort([for p in local.pairs : "${p.source}/${p.username}" if !contains(local.group, p.username)])
}
```

- [ ] **Step 4: Run it to verify it passes**

Run: `terraform -chdir=modules/unit_selection init -backend=false && terraform -chdir=modules/unit_selection test`
Expected: `2 passed, 0 failed`

- [ ] **Step 5: Commit**

```bash
git add modules/unit_selection
git commit -m "feat: select user units from Entra group and mapping

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 3: `modules/source_vault`

Per source: Key Vault (RBAC), diagnostics, access connector + UC service credential (get/list), UC Key Vault
connection, and the Key Vault-backed schema in the secrets catalog. No unit tests (lean); validated by
`terraform validate` here and exercised by E1–E6.

**Files:**
- Create: `modules/source_vault/versions.tf`, `variables.tf`, `main.tf`, `outputs.tf`

**Interfaces:**
- Consumes: nothing from earlier tasks.
- Produces: outputs `key_vault_id`, `key_vault_name`, `key_vault_uri`, `schema_full_name` (`<catalog>.<source>`).

- [ ] **Step 1: `modules/source_vault/versions.tf`**

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
  }
}
```

- [ ] **Step 2: `modules/source_vault/variables.tf`**

```hcl
variable "source_name" {
  type = string
  validation {
    condition     = can(regex("^[a-z][a-z0-9_]{0,30}$", var.source_name))
    error_message = "Source names must match ^[a-z][a-z0-9_]{0,30}$."
  }
}

variable "key_vault_name" { type = string }
variable "resource_group_name" { type = string }
variable "location" { type = string }
variable "tenant_id" { type = string }
variable "log_analytics_workspace_id" { type = string }
variable "secrets_catalog_name" { type = string }
variable "platform_sp_object_id" { type = string }
variable "platform_sp_application_id" { type = string }

variable "purge_protection_enabled" {
  type    = bool
  default = true
}

variable "network" {
  description = "Key Vault firewall. Networking (private endpoints, NCC) is a customer prerequisite."
  type = object({
    default_action = string
    ip_rules       = list(string)
  })
  default = { default_action = "Deny", ip_rules = [] }
}
```

- [ ] **Step 3: `modules/source_vault/main.tf`**

```hcl
resource "azurerm_key_vault" "this" {
  name                       = var.key_vault_name
  resource_group_name        = var.resource_group_name
  location                   = var.location
  tenant_id                  = var.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  purge_protection_enabled   = var.purge_protection_enabled
  soft_delete_retention_days = 90

  network_acls {
    default_action = var.network.default_action
    bypass         = "AzureServices"
    ip_rules       = var.network.ip_rules
  }
}

resource "azurerm_monitor_diagnostic_setting" "kv" {
  name                       = "to-log-analytics"
  target_resource_id         = azurerm_key_vault.this.id
  log_analytics_workspace_id = var.log_analytics_workspace_id

  enabled_log {
    category = "AuditEvent"
  }
}

resource "azurerm_databricks_access_connector" "reader" {
  name                = "${var.key_vault_name}-reader"
  resource_group_name = var.resource_group_name
  location            = var.location
  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_role_assignment" "reader" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_databricks_access_connector.reader.identity[0].principal_id
}

# Placeholders (create), offboarding (delete) and Terraform refresh (get). See docs/security.md.
resource "azurerm_role_assignment" "platform_sp" {
  scope                = azurerm_key_vault.this.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = var.platform_sp_object_id
}

resource "databricks_credential" "reader" {
  name    = "${var.source_name}_kv_reader"
  purpose = "SERVICE"
  comment = "Read-only access to ${var.key_vault_name}. Managed by nominal-credential-manager."
  azure_managed_identity {
    access_connector_id = azurerm_databricks_access_connector.reader.id
  }
  depends_on = [azurerm_role_assignment.reader]
}

resource "databricks_connection" "key_vault" {
  name            = "${var.source_name}_key_vault"
  connection_type = "AZURE_KEY_VAULT"
  comment         = "Key Vault backing ${var.secrets_catalog_name}.${var.source_name}. Managed by nominal-credential-manager."
  options = {
    vault_name = azurerm_key_vault.this.name
    credential = databricks_credential.reader.name
  }
}

resource "databricks_grants" "key_vault_connection" {
  foreign_connection = databricks_connection.key_vault.name
  grant {
    principal  = var.platform_sp_application_id
    privileges = ["USE_CONNECTION"]
  }
}

resource "databricks_schema" "secrets" {
  catalog_name = var.secrets_catalog_name
  name         = var.source_name
  owner        = var.platform_sp_application_id
  comment      = "External secrets for ${var.source_name} (Key Vault ${var.key_vault_name}). Managed by nominal-credential-manager."

  secret_storage {
    storage_type    = "STORAGE_TYPE_EXTERNAL"
    connection_name = databricks_connection.key_vault.name
  }
}
```

- [ ] **Step 4: `modules/source_vault/outputs.tf`**

```hcl
output "key_vault_id" { value = azurerm_key_vault.this.id }
output "key_vault_name" { value = azurerm_key_vault.this.name }
output "key_vault_uri" { value = azurerm_key_vault.this.vault_uri }
output "schema_full_name" { value = "${var.secrets_catalog_name}.${databricks_schema.secrets.name}" }
```

- [ ] **Step 5: Validate**

Run: `terraform -chdir=modules/source_vault init -backend=false && terraform -chdir=modules/source_vault validate`
Expected: `Success! The configuration is valid.`
If validate rejects `rbac_authorization_enabled`, the installed azurerm is older than the rename: raise the azurerm
lower bound in `versions.tf` until it validates. Do **not** switch to access policies.

- [ ] **Step 6: Commit**

```bash
git add modules/source_vault
git commit -m "feat: per-source Key Vault and Key Vault-backed UC secret schema

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 4: `modules/expiry_notifier`

ACS Email (Azure-managed domain by default), a Logic App deployed from `workflow.json` with a system-assigned
identity, an Event Grid system topic + subscription per vault. The workflow handles the Event Grid validation
handshake, reads **metadata only** (list versions), sends only for `status=active` + `managed-by` tag, and
otherwise does nothing.

**Files:**
- Create: `modules/expiry_notifier/versions.tf`, `variables.tf`, `workflow.json`, `main.tf`, `outputs.tf`

**Interfaces:**
- Consumes: vault IDs/names (from `source_vault` outputs, wired in Task 7); `app_url` (from `credential_app`).
- Produces: outputs `logic_app_name`, `logic_app_principal_id`, `sender_address`.

- [ ] **Step 1: `modules/expiry_notifier/versions.tf`**

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
  }
}
```

- [ ] **Step 2: `modules/expiry_notifier/variables.tf`**

```hcl
variable "name_prefix" {
  description = "Globally-unique prefix for ACS and Logic App names, e.g. ncm-contoso."
  type        = string
}
variable "resource_group_name" { type = string }
variable "location" { type = string }
variable "app_url" { type = string }

variable "vaults" {
  description = "source name => Key Vault resource ID."
  type        = map(string)
}

variable "data_location" {
  type    = string
  default = "Europe"
}

variable "custom_domain" {
  description = "Optional customer-verified sender domain (DNS verification is manual, see docs/deployment.md)."
  type        = string
  default     = null
}
```

- [ ] **Step 3: `modules/expiry_notifier/workflow.json`**

```json
{
  "$schema": "https://schema.management.azure.com/providers/Microsoft.Logic/schemas/2016-06-01/workflowdefinition.json#",
  "contentVersion": "1.0.0.0",
  "parameters": {
    "acsEndpoint": { "type": "String" },
    "senderAddress": { "type": "String" },
    "appUrl": { "type": "String" },
    "managedByTag": { "type": "String" }
  },
  "triggers": {
    "manual": { "type": "Request", "kind": "Http", "inputs": { "schema": { "type": "array" } } }
  },
  "actions": {
    "Is_validation": {
      "type": "If",
      "runAfter": {},
      "expression": {
        "and": [ { "equals": [ "@triggerBody()?[0]?['eventType']", "Microsoft.EventGrid.SubscriptionValidationEvent" ] } ]
      },
      "actions": {
        "Validation_response": {
          "type": "Response",
          "kind": "Http",
          "inputs": { "statusCode": 200, "body": { "validationResponse": "@triggerBody()?[0]?['data']?['validationCode']" } }
        }
      },
      "else": {
        "actions": {
          "For_each_event": {
            "type": "Foreach",
            "foreach": "@triggerBody()",
            "actions": {
              "Get_versions": {
                "type": "Http",
                "inputs": {
                  "method": "GET",
                  "uri": "@{concat('https://', items('For_each_event')?['data']?['VaultName'], '.vault.azure.net/secrets/', items('For_each_event')?['data']?['ObjectName'], '/versions?api-version=7.4')}",
                  "authentication": { "type": "ManagedServiceIdentity", "audience": "https://vault.azure.net" }
                }
              },
              "Find_version": {
                "type": "Query",
                "runAfter": { "Get_versions": [ "Succeeded" ] },
                "inputs": {
                  "from": "@body('Get_versions')?['value']",
                  "where": "@endsWith(item()?['id'], concat('/', items('For_each_event')?['data']?['Version']))"
                }
              },
              "Should_notify": {
                "type": "If",
                "runAfter": { "Find_version": [ "Succeeded" ] },
                "expression": {
                  "and": [
                    { "greater": [ "@length(body('Find_version'))", 0 ] },
                    { "equals": [ "@first(body('Find_version'))?['tags']?['status']", "active" ] },
                    { "equals": [ "@first(body('Find_version'))?['tags']?['managed-by']", "@parameters('managedByTag')" ] }
                  ]
                },
                "actions": {
                  "Send_email": {
                    "type": "Http",
                    "inputs": {
                      "method": "POST",
                      "uri": "@{concat(parameters('acsEndpoint'), '/emails:send?api-version=2023-03-31')}",
                      "headers": { "Content-Type": "application/json" },
                      "body": {
                        "senderAddress": "@parameters('senderAddress')",
                        "recipients": { "to": [ { "address": "@{first(body('Find_version'))?['tags']?['owner']}" } ] },
                        "content": {
                          "subject": "@{if(equals(items('For_each_event')?['eventType'], 'Microsoft.KeyVault.SecretExpired'), 'Your database password has expired', 'Your database password expires soon')}",
                          "plainText": "@{concat('The password stored for source ', first(body('Find_version'))?['tags']?['source'], ' expires on ', formatDateTime(addSeconds('1970-01-01T00:00:00Z', int(items('For_each_event')?['data']?['EXP'])), 'yyyy-MM-dd'), '. Change it on the database first, then update it here: ', parameters('appUrl'))}"
                        }
                      },
                      "authentication": { "type": "ManagedServiceIdentity", "audience": "https://communication.azure.com" }
                    }
                  }
                },
                "else": { "actions": {} }
              }
            }
          },
          "Ack": {
            "type": "Response",
            "kind": "Http",
            "runAfter": { "For_each_event": [ "Succeeded" ] },
            "inputs": { "statusCode": 200 }
          }
        }
      }
    }
  },
  "outputs": {}
}
```

- [ ] **Step 4: `modules/expiry_notifier/main.tf`**

```hcl
locals {
  logic_app_name = "${var.name_prefix}-expiry-notifier"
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
  name                 = "expiry-to-logic-app"
  system_topic         = azurerm_eventgrid_system_topic.vault[each.key].name
  resource_group_name  = var.resource_group_name
  included_event_types = ["Microsoft.KeyVault.SecretNearExpiry", "Microsoft.KeyVault.SecretExpired"]

  webhook_endpoint {
    url                  = local.workflow_outputs.callbackUrl.value
    max_events_per_batch = 1
  }
}
```

- [ ] **Step 5: `modules/expiry_notifier/outputs.tf`**

```hcl
output "logic_app_name" { value = local.logic_app_name }
output "logic_app_principal_id" { value = local.workflow_outputs.principalId.value }
output "sender_address" { value = local.sender_address }
```

- [ ] **Step 6: Validate**

Run: `terraform -chdir=modules/expiry_notifier init -backend=false && terraform -chdir=modules/expiry_notifier validate && python3 -c "import json;json.load(open('modules/expiry_notifier/workflow.json'))"`
Expected: `Success! The configuration is valid.` and no JSON error.

- [ ] **Step 7: Commit**

```bash
git add modules/expiry_notifier
git commit -m "feat: expiry notifier with Event Grid, Logic App and ACS Email

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 5: Credential App (Python) with the ownership test

**Files:**
- Create: `app/credential_app/config.py`, `manifest.py`, `vault.py`, `strings.py`, `web.py`, `main.py`,
  `app/credential_app/templates/index.html`, `app/app.yaml`, `app/requirements.txt`, `app/tests/test_ownership.py`

**Interfaces:**
- Consumes: `credential_app.naming` (not needed at runtime: names come from the manifest).
- Produces (used by Task 6 Terraform):
  - `config.json` at the app root, schema:
    `{"sources": {"<name>": {"display_name": str, "vault_uri": str, "password_lifetime_days": int}},
      "manifest_path": "/Volumes/<cat>/<schema>/<vol>/manifest.json", "identity_header": "x-forwarded-email",
      "max_password_length": 256, "writes_per_minute": 5, "tenant_id": str, "writer_client_id": str}`
  - manifest JSON (written by Task 8): `{"version": 1, "users": {"<lower username>": [{"source": str,
      "secret_name": str, "catalog": str}]}}`
  - env var `WRITER_CLIENT_SECRET` (from app resource `writer-client-secret`).
  - Python: `create_app(config: AppConfig, manifest: ManifestStore, vault: VaultWriter, now=...) -> FastAPI`;
    `CSRF_COOKIE = "ncm_csrf"`; `VaultWriter` protocol with `set_password(vault_uri, secret_name, value,
    expires_on, tags) -> None` and `latest_metadata(vault_uri, secret_name) -> SecretStatus | None`.

- [ ] **Step 1: Write the failing test `app/tests/test_ownership.py`**

```python
import json

from fastapi.testclient import TestClient

from credential_app.config import AppConfig, SourceConfig
from credential_app.manifest import ManifestStore
from credential_app.web import CSRF_COOKIE, create_app


class FakeVault:
    def __init__(self):
        self.writes = []

    def set_password(self, vault_uri, secret_name, value, expires_on, tags):
        self.writes.append((vault_uri, secret_name, tags["owner"]))

    def latest_metadata(self, vault_uri, secret_name):
        return None


def test_caller_cannot_write_a_source_outside_their_manifest():
    config = AppConfig(
        sources={
            "pg_main": SourceConfig("pg_main", "PG main", "https://kv-main.vault.azure.net/", 90),
            "pg_extra": SourceConfig("pg_extra", "PG extra", "https://kv-extra.vault.azure.net/", 90),
        },
        manifest_path="unused",
    )
    manifest_doc = {"version": 1, "users": {"alice@contoso.com": [
        {"source": "pg_main", "secret_name": "u-alice", "catalog": "fed_pg_main_alice_7c33b2"}]}}
    manifest = ManifestStore(lambda: json.dumps(manifest_doc).encode())
    vault = FakeVault()
    client = TestClient(create_app(config, manifest, vault))
    client.cookies.set(CSRF_COOKIE, "t")
    headers = {"X-Forwarded-Email": "Alice@Contoso.com"}
    form = {"password": "p@ss word", "confirm": "p@ss word", "csrf": "t"}

    denied = client.post("/sources/pg_extra/password", data=form, headers=headers)
    assert denied.status_code == 404
    assert vault.writes == []

    allowed = client.post("/sources/pg_main/password", data=form, headers=headers)
    assert allowed.status_code == 200
    assert vault.writes == [("https://kv-main.vault.azure.net/", "u-alice", "alice@contoso.com")]
```

- [ ] **Step 2: Run it to verify it fails**

Run: `cd app && uv run --python 3.11 pytest tests/test_ownership.py -v`
Expected: FAIL with `ModuleNotFoundError: No module named 'credential_app.config'`

- [ ] **Step 3: `app/credential_app/config.py`**

```python
import json
import os
from dataclasses import dataclass, field


@dataclass(frozen=True)
class SourceConfig:
    name: str
    display_name: str
    vault_uri: str
    password_lifetime_days: int


@dataclass(frozen=True)
class AppConfig:
    sources: dict[str, SourceConfig]
    manifest_path: str
    identity_header: str = "x-forwarded-email"
    max_password_length: int = 256
    writes_per_minute: int = 5
    tenant_id: str = ""
    writer_client_id: str = ""
    dev_user: str | None = field(default=None)


def load_config(path: str) -> AppConfig:
    with open(path, encoding="utf-8") as fh:
        raw = json.load(fh)
    sources = {
        name: SourceConfig(name, s["display_name"], s["vault_uri"], int(s["password_lifetime_days"]))
        for name, s in raw["sources"].items()
    }
    dev_user = os.environ.get("NCM_DEV_USER") if os.environ.get("NCM_DEV_MODE") == "1" else None
    return AppConfig(
        sources=sources,
        manifest_path=raw["manifest_path"],
        identity_header=raw.get("identity_header", "x-forwarded-email"),
        max_password_length=int(raw.get("max_password_length", 256)),
        writes_per_minute=int(raw.get("writes_per_minute", 5)),
        tenant_id=raw["tenant_id"],
        writer_client_id=raw["writer_client_id"],
        dev_user=dev_user.lower() if dev_user else None,
    )
```

- [ ] **Step 4: `app/credential_app/manifest.py`**

```python
import json
import threading
import time
from collections.abc import Callable
from dataclasses import dataclass


@dataclass(frozen=True)
class Unit:
    source: str
    secret_name: str
    catalog: str


class ManifestStore:
    """Units manifest written by the users stack; cached for ttl_seconds."""

    def __init__(self, loader: Callable[[], bytes], ttl_seconds: float = 60, clock=time.monotonic):
        self._loader = loader
        self._ttl = ttl_seconds
        self._clock = clock
        self._lock = threading.Lock()
        self._loaded_at: float | None = None
        self._users: dict[str, list[Unit]] = {}

    def units_for(self, username: str) -> list[Unit]:
        with self._lock:
            if self._loaded_at is None or self._clock() - self._loaded_at > self._ttl:
                doc = json.loads(self._loader())
                self._users = {
                    user.lower(): [Unit(u["source"], u["secret_name"], u["catalog"]) for u in units]
                    for user, units in doc.get("users", {}).items()
                }
                self._loaded_at = self._clock()
            return list(self._users.get(username.lower(), []))
```

- [ ] **Step 5: `app/credential_app/vault.py`**

```python
from dataclasses import dataclass
from datetime import datetime
from typing import Protocol

from azure.core.exceptions import HttpResponseError, ResourceNotFoundError, ServiceRequestError
from azure.keyvault.secrets import SecretClient


class VaultPermissionError(Exception):
    """Key Vault refused the call (401/403): configuration problem."""


class VaultUnavailableError(Exception):
    """Network error, timeout or unexpected Key Vault status."""


@dataclass(frozen=True)
class SecretStatus:
    status: str
    updated_on: datetime | None
    expires_on: datetime | None


class VaultWriter(Protocol):
    def set_password(self, vault_uri: str, secret_name: str, value: str, expires_on: datetime,
                     tags: dict[str, str]) -> None: ...

    def latest_metadata(self, vault_uri: str, secret_name: str) -> SecretStatus | None: ...


def _translate(exc: HttpResponseError) -> Exception:
    if exc.status_code in (401, 403):
        return VaultPermissionError(str(exc.status_code))
    return VaultUnavailableError(str(exc.status_code))


class AzureVaultWriter:
    """Set-only writer. Never calls get_secret: the writer SP has no permission to read values."""

    def __init__(self, credential):
        self._credential = credential
        self._clients: dict[str, SecretClient] = {}

    def _client(self, vault_uri: str) -> SecretClient:
        if vault_uri not in self._clients:
            self._clients[vault_uri] = SecretClient(vault_url=vault_uri, credential=self._credential, retry_total=1)
        return self._clients[vault_uri]

    def set_password(self, vault_uri, secret_name, value, expires_on, tags):
        try:
            self._client(vault_uri).set_secret(
                secret_name, value, expires_on=expires_on, tags=tags, content_type="password")
        except HttpResponseError as exc:
            raise _translate(exc) from None
        except ServiceRequestError:
            raise VaultUnavailableError("network") from None

    def latest_metadata(self, vault_uri, secret_name):
        try:
            versions = [p for p in self._client(vault_uri).list_properties_of_secret_versions(secret_name)
                        if p.enabled]
        except ResourceNotFoundError:
            return None
        except HttpResponseError as exc:
            raise _translate(exc) from None
        except ServiceRequestError:
            raise VaultUnavailableError("network") from None
        if not versions:
            return None
        latest = max(versions, key=lambda p: p.created_on)
        return SecretStatus((latest.tags or {}).get("status", "unknown"),
                            latest.updated_on or latest.created_on, latest.expires_on)
```

- [ ] **Step 6: `app/credential_app/strings.py`**

```python
TITLE = "Database credentials"
INTRO = ("Change your password on the database first, then enter the same password here. "
         "It is stored in Azure Key Vault and nobody can read it back, including you.")
NO_UNITS = "You have no database sources assigned. Contact the platform team."
NOT_SET = "not set yet"
SET_ON = "set on {updated}, expires on {expires}"
STATUS_UNKNOWN = "status unavailable"
SAVED = "Saved for {source}. It expires on {expires} and takes effect on the next connection refresh."
MISMATCH = "The two passwords do not match."
INVALID_LENGTH = "The password must be between 1 and {max} characters."
RATE_LIMITED = "Too many changes in a short time. Wait a minute and try again."
CONFIG_PROBLEM = "Configuration problem. Contact the platform team."
UNAVAILABLE = "Key Vault is not reachable right now. Try again later."
UNAUTHENTICATED = "Not authenticated."
CSRF_FAILED = "Session expired. Reload the page and try again."
NOT_FOUND = "Not found."
```

- [ ] **Step 7: `app/credential_app/templates/index.html`**

```html
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>{{ s.TITLE }}</title>
  <style>
    body { font-family: system-ui, sans-serif; max-width: 46rem; margin: 2rem auto; padding: 0 1rem; }
    .msg { padding: .6rem; background: #e6f4ea; } .err { padding: .6rem; background: #fce8e6; }
    fieldset { margin: 1rem 0; } label { display: block; margin: .4rem 0; }
  </style>
</head>
<body>
  <h1>{{ s.TITLE }}</h1>
  <p>{{ s.INTRO }}</p>
  {% if message %}<p class="msg">{{ message }}</p>{% endif %}
  {% if error %}<p class="err">{{ error }}</p>{% endif %}
  {% if not rows %}<p>{{ s.NO_UNITS }}</p>{% endif %}
  {% for row in rows %}
  <form method="post" action="/sources/{{ row.source }}/password" autocomplete="off">
    <fieldset>
      <legend>{{ row.display_name }} — <code>{{ row.catalog }}</code></legend>
      <p>{{ row.status }}</p>
      <input type="hidden" name="csrf" value="{{ csrf }}">
      <label>New password <input type="password" name="password" maxlength="{{ max_len }}" required></label>
      <label>Repeat password <input type="password" name="confirm" maxlength="{{ max_len }}" required></label>
      <button type="submit">Save</button>
    </fieldset>
  </form>
  {% endfor %}
</body>
</html>
```

- [ ] **Step 8: `app/credential_app/web.py`**

```python
import json
import logging
import secrets as pysecrets
import time
from collections import defaultdict, deque
from collections.abc import Callable
from datetime import UTC, datetime, timedelta
from pathlib import Path

from fastapi import FastAPI, Form, Request
from fastapi.responses import PlainTextResponse
from fastapi.templating import Jinja2Templates

from . import strings
from .config import AppConfig
from .manifest import ManifestStore
from .vault import VaultPermissionError, VaultUnavailableError, VaultWriter

CSRF_COOKIE = "ncm_csrf"
MANAGED_BY = "nominal-credential-manager"
audit_log = logging.getLogger("credential_app.audit")
templates = Jinja2Templates(directory=str(Path(__file__).parent / "templates"))


def create_app(config: AppConfig, manifest: ManifestStore, vault: VaultWriter,
               now: Callable[[], datetime] = lambda: datetime.now(UTC)) -> FastAPI:
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    recent_writes: dict[str, deque[float]] = defaultdict(deque)

    def current_user(request: Request) -> str | None:
        value = request.headers.get(config.identity_header)
        if value and value.strip():
            return value.strip().lower()
        return config.dev_user

    def rate_limited(user: str) -> bool:
        window = recent_writes[user]
        cutoff = time.monotonic() - 60
        while window and window[0] < cutoff:
            window.popleft()
        if len(window) >= config.writes_per_minute:
            return True
        window.append(time.monotonic())
        return False

    def audit(user: str, source: str, secret_name: str, result: str) -> None:
        audit_log.info(json.dumps({"event": "set_password", "user": user, "source": source,
                                   "secret_name": secret_name, "result": result}))

    def status_text(source_uri: str, secret_name: str) -> str:
        try:
            meta = vault.latest_metadata(source_uri, secret_name)
        except (VaultPermissionError, VaultUnavailableError):
            return strings.STATUS_UNKNOWN
        if meta is None or meta.status != "active":
            return strings.NOT_SET
        fmt = lambda d: d.date().isoformat() if d else "-"  # noqa: E731
        return strings.SET_ON.format(updated=fmt(meta.updated_on), expires=fmt(meta.expires_on))

    def render(request: Request, user: str, status_code: int = 200,
               message: str | None = None, error: str | None = None):
        rows = []
        for unit in manifest.units_for(user):
            src = config.sources.get(unit.source)
            if src is None:
                continue
            rows.append({"source": unit.source, "display_name": src.display_name, "catalog": unit.catalog,
                         "status": status_text(src.vault_uri, unit.secret_name)})
        token = request.cookies.get(CSRF_COOKIE) or pysecrets.token_urlsafe(32)
        response = templates.TemplateResponse(
            request, "index.html",
            {"s": strings, "rows": rows, "csrf": token, "max_len": config.max_password_length,
             "message": message, "error": error},
            status_code=status_code)
        response.set_cookie(CSRF_COOKIE, token, httponly=True, secure=True, samesite="strict")
        return response

    @app.middleware("http")
    async def no_store(request: Request, call_next):
        response = await call_next(request)
        response.headers["Cache-Control"] = "no-store"
        return response

    @app.get("/healthz")
    def healthz():
        return PlainTextResponse("ok")

    @app.get("/")
    def index(request: Request):
        user = current_user(request)
        if not user:
            return PlainTextResponse(strings.UNAUTHENTICATED, status_code=401)
        return render(request, user)

    @app.post("/sources/{source}/password")
    def set_password(request: Request, source: str, password: str = Form(""), confirm: str = Form(""),
                     csrf: str = Form("")):
        user = current_user(request)
        if not user:
            return PlainTextResponse(strings.UNAUTHENTICATED, status_code=401)
        cookie = request.cookies.get(CSRF_COOKIE)
        if not cookie or not pysecrets.compare_digest(cookie, csrf):
            return PlainTextResponse(strings.CSRF_FAILED, status_code=403)
        unit = next((u for u in manifest.units_for(user) if u.source == source), None)
        src = config.sources.get(source)
        if unit is None or src is None:
            return PlainTextResponse(strings.NOT_FOUND, status_code=404)
        if password != confirm:
            return render(request, user, 400, error=strings.MISMATCH)
        if not password or len(password) > config.max_password_length:
            return render(request, user, 400, error=strings.INVALID_LENGTH.format(max=config.max_password_length))
        if rate_limited(user):
            return render(request, user, 429, error=strings.RATE_LIMITED)
        expires = now() + timedelta(days=src.password_lifetime_days)
        tags = {"owner": user, "source": source, "status": "active", "managed-by": MANAGED_BY}
        try:
            vault.set_password(src.vault_uri, unit.secret_name, password, expires, tags)
        except VaultPermissionError:
            audit(user, source, unit.secret_name, "denied")
            return render(request, user, 502, error=strings.CONFIG_PROBLEM)
        except VaultUnavailableError:
            audit(user, source, unit.secret_name, "unavailable")
            return render(request, user, 503, error=strings.UNAVAILABLE)
        audit(user, source, unit.secret_name, "ok")
        return render(request, user, 200, message=strings.SAVED.format(
            source=src.display_name, expires=expires.date().isoformat()))

    return app
```

- [ ] **Step 9: Run the test to verify it passes**

Run: `cd app && uv run --python 3.11 pytest -v`
Expected: `2 passed` (naming parity + ownership)

- [ ] **Step 10: `app/credential_app/main.py`, `app/app.yaml`, `app/requirements.txt`**

```python
import logging
import os
from pathlib import Path

from azure.identity import ClientSecretCredential
from databricks.sdk import WorkspaceClient

from .config import load_config
from .manifest import ManifestStore
from .vault import AzureVaultWriter
from .web import create_app

logging.basicConfig(level=logging.INFO, format="%(message)s")
config = load_config(os.environ.get("NCM_CONFIG", str(Path(__file__).resolve().parent.parent / "config.json")))
credential = ClientSecretCredential(config.tenant_id, config.writer_client_id, os.environ["WRITER_CLIENT_SECRET"])
workspace = WorkspaceClient()
manifest = ManifestStore(lambda: workspace.files.download(config.manifest_path).contents.read())
app = create_app(config, manifest, AzureVaultWriter(credential))
```

```yaml
command: ["uvicorn", "credential_app.main:app", "--host", "0.0.0.0", "--port", "8000"]
env:
  - name: WRITER_CLIENT_SECRET
    valueFrom: writer-client-secret
```

```text
fastapi>=0.115
uvicorn>=0.30
jinja2>=3.1
python-multipart>=0.0.9
azure-identity>=1.17
azure-keyvault-secrets>=4.8
databricks-sdk>=0.40
```

- [ ] **Step 11: Lint and re-run tests**

Run: `cd app && uv run --python 3.11 ruff check . && uv run --python 3.11 pytest -v`
Expected: `All checks passed!` and `2 passed`

- [ ] **Step 12: Commit**

```bash
git add app
git commit -m "feat: self-service Credential App (set-only Key Vault writer)

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 6: `modules/credential_app` (Terraform)

Writer SP (Entra app + client secret rotated every 180 days), Databricks secret scope holding it, upload of the app
code + generated `config.json` into the deployer's **home folder** (not `/Shared`, which all users can modify — code
tampering would capture typed passwords), the `databricks_app` with its two resources, and `CAN_USE` for the group.

**Files:**
- Create: `modules/credential_app/versions.tf`, `variables.tf`, `main.tf`, `outputs.tf`

**Interfaces:**
- Consumes: `config.json` schema and resource name `writer-client-secret` from Task 5.
- Produces: outputs `app_name`, `app_url`, `writer_sp_object_id`, `source_code_path`.

- [ ] **Step 1: `modules/credential_app/versions.tf`**

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    azuread    = { source = "hashicorp/azuread", version = "~> 3.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
    time       = { source = "hashicorp/time", version = "~> 0.12" }
  }
}
```

- [ ] **Step 2: `modules/credential_app/variables.tf`**

```hcl
variable "app_name" {
  type    = string
  default = "nominal-credential-app"
}
variable "app_source_dir" { type = string }
variable "tenant_id" { type = string }
variable "users_group_name" { type = string }
variable "manifest_path" { type = string }
variable "manifest_volume_full_name" { type = string }

variable "sources" {
  description = "source name => {display_name, vault_uri, password_lifetime_days}"
  type = map(object({
    display_name           = string
    vault_uri              = string
    password_lifetime_days = number
  }))
}

variable "identity_header" {
  type    = string
  default = "x-forwarded-email"
}

variable "max_password_length" {
  type    = number
  default = 256
}

variable "secret_scope_name" {
  type    = string
  default = "nominal-credential-app"
}
```

- [ ] **Step 3: `modules/credential_app/main.tf`**

```hcl
data "databricks_current_user" "deployer" {}

locals {
  app_path = "${data.databricks_current_user.deployer.home}/${var.app_name}"
  app_files = setunion(
    fileset(var.app_source_dir, "credential_app/*.py"),
    fileset(var.app_source_dir, "credential_app/templates/*.html"),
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
}

resource "azuread_service_principal" "writer" {
  client_id = azuread_application.writer.client_id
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

resource "databricks_workspace_file" "code" {
  for_each = local.app_files
  source   = "${var.app_source_dir}/${each.value}"
  path     = "${local.app_path}/${each.value}"
}

resource "databricks_workspace_file" "config" {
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
```

- [ ] **Step 4: `modules/credential_app/outputs.tf`**

```hcl
output "app_name" { value = databricks_app.this.name }
output "app_url" { value = databricks_app.this.url }
output "writer_sp_object_id" { value = azuread_service_principal.writer.object_id }
output "source_code_path" { value = local.app_path }
```

- [ ] **Step 5: Validate**

Run: `terraform -chdir=modules/credential_app init -backend=false && terraform -chdir=modules/credential_app validate`
Expected: `Success! The configuration is valid.`

- [ ] **Step 6: Commit**

```bash
git add modules/credential_app
git commit -m "feat: Terraform module for the Credential App and its writer SP

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 7: `stacks/platform` + `config/sources.example.yaml`

**Files:**
- Create: `config/sources.example.yaml`, `stacks/platform/versions.tf`, `variables.tf`, `main.tf`, `outputs.tf`,
  `stacks/platform/terraform.tfvars.example`

**Interfaces:**
- Consumes: modules `source_vault`, `expiry_notifier`, `credential_app`.
- Produces (outputs used by `stacks/users` tfvars and e2e): `platform_sp_application_id`, `platform_sp_object_id`,
  `secrets_catalog_name`, `manifest_volume_path` (`/Volumes/<cat>/admin/manifest`), `app_name`, `app_url`,
  `app_source_code_path`, `logic_app_name`, `key_vaults` (source → name).
- `sources.yaml` schema (read by both stacks):

```yaml
sources:
  <source_name>:
    display_name: string
    connection_type: ORACLE | TERADATA | POSTGRESQL | SQLSERVER | MYSQL | ...
    key_vault_name: string          # globally unique, 3-24 chars
    password_lifetime_days: number
    connection_options: { host: string, port: string, ... }   # no user/password here
    catalog_options: { ... }        # e.g. service_name (Oracle), database (PostgreSQL)
```

- [ ] **Step 1: `config/sources.example.yaml`**

```yaml
# Copy to config/sources.yaml. user/password are added per user by the users stack; never put them here.
sources:
  oracle_dwh:
    display_name: Oracle DWH
    connection_type: ORACLE
    key_vault_name: kv-ncm-oracle-dwh
    password_lifetime_days: 90
    connection_options:
      host: oracle-dwh.contoso.internal
      port: "1521"
    catalog_options:
      service_name: DWH
  teradata_edw:
    display_name: Teradata EDW
    connection_type: TERADATA
    key_vault_name: kv-ncm-teradata-edw
    password_lifetime_days: 90
    connection_options:
      host: teradata-edw.contoso.internal
      port: "1025"
    catalog_options: {}
```

- [ ] **Step 2: `stacks/platform/versions.tf`**

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    azuread    = { source = "hashicorp/azuread", version = "~> 3.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
    time       = { source = "hashicorp/time", version = "~> 0.12" }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

provider "azuread" {}

provider "databricks" {
  host = var.databricks_host
}
```

- [ ] **Step 3: `stacks/platform/variables.tf`**

```hcl
variable "subscription_id" { type = string }
variable "resource_group_name" { type = string }
variable "location" { type = string }
variable "name_prefix" {
  description = "Globally-unique prefix, e.g. ncm-contoso."
  type        = string
}
variable "databricks_host" { type = string }
variable "databricks_workspace_resource_id" { type = string }
variable "log_analytics_workspace_id" { type = string }
variable "users_group_display_name" {
  description = "Databricks account group (synced from Entra, assigned to the workspace) whose members get user units."
  type        = string
}

variable "sources_file" {
  type    = string
  default = "../../config/sources.yaml"
}

variable "secrets_catalog_name" {
  type    = string
  default = "nominal_credentials"
}

variable "secrets_catalog_storage_root" {
  description = "Managed storage for the secrets catalog (needed when the metastore has no root storage)."
  type        = string
  default     = null
}

variable "key_vault_network" {
  type = object({
    default_action = string
    ip_rules       = list(string)
  })
  default = { default_action = "Deny", ip_rules = [] }
}

variable "key_vault_purge_protection" {
  type    = bool
  default = true
}

variable "platform_sp_federated_credentials" {
  description = "Optional OIDC federated credentials for CI (e.g. GitHub Actions) for the platform SP."
  type = list(object({
    display_name = string
    issuer       = string
    subject      = string
  }))
  default = []
}

variable "notifier_custom_domain" {
  type    = string
  default = null
}
```

- [ ] **Step 4: `stacks/platform/main.tf`**

```hcl
data "azurerm_client_config" "current" {}
data "azurerm_resource_group" "this" { name = var.resource_group_name }
data "databricks_current_metastore" "this" {}

locals {
  sources = yamldecode(file(var.sources_file)).sources
}

# --- Platform SP: runs the users stack, owns secret schemas, connections and catalogs ---
resource "azuread_application" "platform" {
  display_name = "${var.name_prefix}-platform"
}

resource "azuread_service_principal" "platform" {
  client_id = azuread_application.platform.client_id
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
}

resource "databricks_grant" "platform_metastore" {
  metastore  = data.databricks_current_metastore.this.id
  principal  = databricks_service_principal.platform.application_id
  privileges = ["CREATE_CONNECTION", "CREATE_CATALOG"]
}

# --- Secrets catalog + manifest volume ---
resource "databricks_catalog" "secrets" {
  name         = var.secrets_catalog_name
  storage_root = var.secrets_catalog_storage_root
  owner        = databricks_service_principal.platform.application_id
  comment      = "Key Vault-backed personal DB passwords. Managed by nominal-credential-manager."
}

resource "databricks_schema" "admin" {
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
  source   = "../../modules/source_vault"
  for_each = local.sources

  source_name                = each.key
  key_vault_name             = each.value.key_vault_name
  resource_group_name        = var.resource_group_name
  location                   = var.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  log_analytics_workspace_id = var.log_analytics_workspace_id
  secrets_catalog_name       = databricks_catalog.secrets.name
  platform_sp_object_id      = azuread_service_principal.platform.object_id
  platform_sp_application_id = databricks_service_principal.platform.application_id
  purge_protection_enabled   = var.key_vault_purge_protection
  network                    = var.key_vault_network
}

# --- Credential App ---
module "credential_app" {
  source = "../../modules/credential_app"

  app_source_dir            = abspath("${path.root}/../../app")
  tenant_id                 = data.azurerm_client_config.current.tenant_id
  users_group_name          = var.users_group_display_name
  manifest_path             = "${databricks_volume.manifest.volume_path}/manifest.json"
  manifest_volume_full_name = "${databricks_catalog.secrets.name}.${databricks_schema.admin.name}.${databricks_volume.manifest.name}"
  sources = {
    for name, s in local.sources : name => {
      display_name           = s.display_name
      vault_uri              = module.source_vault[name].key_vault_uri
      password_lifetime_days = s.password_lifetime_days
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

# --- Expiry notifier ---
module "expiry_notifier" {
  source = "../../modules/expiry_notifier"

  name_prefix         = var.name_prefix
  resource_group_name = var.resource_group_name
  location            = var.location
  app_url             = module.credential_app.app_url
  vaults              = { for name, m in module.source_vault : name => m.key_vault_id }
  custom_domain       = var.notifier_custom_domain
}

resource "azurerm_role_assignment" "notifier" {
  for_each           = module.source_vault
  scope              = each.value.key_vault_id
  role_definition_id = azurerm_role_definition.notifier.role_definition_resource_id
  principal_id       = module.expiry_notifier.logic_app_principal_id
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
```

- [ ] **Step 5: `stacks/platform/outputs.tf`**

```hcl
output "platform_sp_application_id" { value = databricks_service_principal.platform.application_id }
output "platform_sp_object_id" { value = azuread_service_principal.platform.object_id }
output "secrets_catalog_name" { value = databricks_catalog.secrets.name }
output "manifest_volume_path" { value = databricks_volume.manifest.volume_path }
output "app_name" { value = module.credential_app.app_name }
output "app_url" { value = module.credential_app.app_url }
output "app_source_code_path" { value = module.credential_app.source_code_path }
output "logic_app_name" { value = module.expiry_notifier.logic_app_name }
output "key_vaults" { value = { for name, m in module.source_vault : name => m.key_vault_name } }
```

- [ ] **Step 6: `stacks/platform/terraform.tfvars.example`**

```hcl
subscription_id                  = "00000000-0000-0000-0000-000000000000"
resource_group_name              = "rg-nominal-credentials"
location                         = "germanywestcentral"
name_prefix                      = "ncm-contoso"
databricks_host                  = "https://adb-1234567890123456.7.azuredatabricks.net"
databricks_workspace_resource_id = "/subscriptions/.../resourceGroups/.../providers/Microsoft.Databricks/workspaces/..."
log_analytics_workspace_id       = "/subscriptions/.../resourceGroups/.../providers/Microsoft.OperationalInsights/workspaces/..."
users_group_display_name         = "sg-databricks-federation-users"
```

- [ ] **Step 7: Validate**

Run: `terraform -chdir=stacks/platform init -backend=false && terraform -chdir=stacks/platform validate`
Expected: `Success! The configuration is valid.`

- [ ] **Step 8: Commit**

```bash
git add config/sources.example.yaml stacks/platform
git commit -m "feat: platform stack wiring vaults, app, notifier and audit logs

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 8: `modules/user_unit` + `stacks/users` + `config/user_mapping.example.yaml`

**Files:**
- Create: `modules/user_unit/versions.tf`, `variables.tf`, `main.tf`, `outputs.tf`,
  `stacks/users/versions.tf`, `variables.tf`, `main.tf`, `outputs.tf`, `stacks/users/terraform.tfvars.example`,
  `config/user_mapping.example.yaml`

**Interfaces:**
- Consumes: `modules/unit_selection` (`units`, `unmapped_users`, `mapped_but_not_in_group`); platform outputs via
  tfvars (`secrets_catalog_name`, `manifest_volume_path`); `sources.yaml`; manifest schema from Task 5.
- Produces: user unit objects; `manifest.json` in the manifest volume; outputs `units` (key → catalog),
  `unmapped_users`, `mapped_but_not_in_group`.

- [ ] **Step 1: `modules/user_unit/versions.tf`**

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
    random     = { source = "hashicorp/random", version = "~> 3.7" }
  }
}
```

- [ ] **Step 2: `modules/user_unit/variables.tf`**

```hcl
variable "source_name" { type = string }
variable "username" { type = string }
variable "db_username" { type = string }
variable "secret_name" { type = string }
variable "object_name" { type = string }
variable "key_vault_id" { type = string }
variable "secrets_catalog_name" { type = string }
variable "connection_type" { type = string }
variable "connection_options" { type = map(string) }
variable "catalog_options" { type = map(string) }
variable "catalog_privileges" { type = list(string) }

variable "workspace_ids" {
  description = "If non-empty, the catalog is ISOLATED and bound to these workspaces only."
  type        = list(number)
  default     = []
}
```

- [ ] **Step 3: `modules/user_unit/main.tf`**

```hcl
# The placeholder value is ephemeral and written with value_wo: it is never stored in state, and the real
# password (written later by the Credential App) is never read into state either.
ephemeral "random_password" "placeholder" {
  length  = 48
  special = false
}

resource "azurerm_key_vault_secret" "this" {
  name             = var.secret_name
  key_vault_id     = var.key_vault_id
  value_wo         = ephemeral.random_password.placeholder.result
  value_wo_version = 1
  content_type     = "password"
  tags = {
    owner        = var.username
    source       = var.source_name
    status       = "placeholder"
    "managed-by" = "nominal-credential-manager"
  }

  lifecycle {
    ignore_changes = [tags, expiration_date, not_before_date, content_type]
  }
}

# Lookup by name makes Unity Catalog import the new external secret before the connection references it.
data "databricks_secret_uc" "this" {
  full_name  = "${var.secrets_catalog_name}.${var.source_name}.${var.secret_name}"
  depends_on = [azurerm_key_vault_secret.this]
}

resource "databricks_connection" "this" {
  name            = var.object_name
  connection_type = var.connection_type
  comment         = "Named connection for ${var.username}. Managed by nominal-credential-manager."
  options = merge(var.connection_options, {
    user     = var.db_username
    password = "{{secrets/${data.databricks_secret_uc.this.full_name}}}"
  })
}

resource "databricks_catalog" "this" {
  name            = var.object_name
  connection_name = databricks_connection.this.name
  options         = var.catalog_options
  isolation_mode  = length(var.workspace_ids) > 0 ? "ISOLATED" : "OPEN"
  force_destroy   = true
  comment         = "Foreign catalog for ${var.username} on ${var.source_name}. Managed by nominal-credential-manager."
}

resource "databricks_workspace_binding" "this" {
  for_each       = toset([for id in var.workspace_ids : tostring(id)])
  securable_name = databricks_catalog.this.name
  workspace_id   = each.value
}

# Authoritative: any grant added by hand on a user catalog is removed on the next apply.
resource "databricks_grants" "this" {
  catalog = databricks_catalog.this.name
  grant {
    principal  = var.username
    privileges = var.catalog_privileges
  }
}
```

- [ ] **Step 4: `modules/user_unit/outputs.tf`**

```hcl
output "catalog_name" { value = databricks_catalog.this.name }
output "connection_name" { value = databricks_connection.this.name }
```

- [ ] **Step 5: `config/user_mapping.example.yaml`**

```yaml
# Copy to config/user_mapping.yaml. Per source: Databricks username (Entra UPN) => DB username.
# Users get a unit only if they are ALSO members of the Databricks group (synced from Entra).
user_mapping:
  oracle_dwh:
    mario.rossi@contoso.com: U123456
    anna.bianchi@contoso.com: U234567
  teradata_edw:
    mario.rossi@contoso.com: MROSSI
```

- [ ] **Step 6: `stacks/users/versions.tf`**

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm    = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    databricks = { source = "databricks/databricks", version = ">= 1.144" }
    random     = { source = "hashicorp/random", version = "~> 3.7" }
  }
}

# Run as the platform SP (ARM_CLIENT_ID / ARM_TENANT_ID + ARM_USE_OIDC or ARM_CLIENT_SECRET).
provider "azurerm" {
  subscription_id = var.subscription_id
  features {
    key_vault {
      purge_soft_delete_on_destroy    = false
      recover_soft_deleted_secrets    = true
    }
  }
}

provider "databricks" {
  host = var.databricks_host
}
```

- [ ] **Step 7: `stacks/users/variables.tf`**

```hcl
variable "subscription_id" { type = string }
variable "resource_group_name" { type = string }
variable "databricks_host" { type = string }
variable "users_group_display_name" {
  description = "Databricks account group (synced from Entra, assigned to the workspace)."
  type        = string
}
variable "include_service_principals" {
  description = "Also give units to service principals in the group (keyed by application ID). Off by default."
  type        = bool
  default     = false
}
variable "secrets_catalog_name" { type = string }
variable "manifest_volume_path" { type = string }

variable "sources_file" {
  type    = string
  default = "../../config/sources.yaml"
}

variable "user_mapping_file" {
  type    = string
  default = "../../config/user_mapping.yaml"
}

variable "object_prefix" {
  type    = string
  default = "fed"
}

variable "catalog_privileges" {
  type    = list(string)
  default = ["USE_CATALOG", "USE_SCHEMA", "SELECT"]
}

variable "catalog_workspace_ids" {
  type    = list(number)
  default = []
}
```

- [ ] **Step 8: `stacks/users/main.tf`**

```hcl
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
  sp_id    = each.value
}

data "azurerm_key_vault" "source" {
  for_each            = local.sources
  name                = each.value.key_vault_name
  resource_group_name = var.resource_group_name
}

module "selection" {
  source          = "../../modules/unit_selection"
  source_names    = keys(local.sources)
  group_usernames = concat(
    [for u in data.databricks_user.member : u.user_name],
    [for sp in data.databricks_service_principal.member : sp.application_id],
  )
  user_mapping    = local.mapping
  object_prefix   = var.object_prefix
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
```

- [ ] **Step 9: `stacks/users/outputs.tf` and `terraform.tfvars.example`**

```hcl
output "units" { value = { for k, m in module.unit : k => m.catalog_name } }
output "unmapped_users" { value = module.selection.unmapped_users }
output "mapped_but_not_in_group" { value = module.selection.mapped_but_not_in_group }
```

```hcl
subscription_id          = "00000000-0000-0000-0000-000000000000"
resource_group_name      = "rg-nominal-credentials"
databricks_host          = "https://adb-1234567890123456.7.azuredatabricks.net"
users_group_display_name = "sg-databricks-federation-users"
secrets_catalog_name     = "nominal_credentials"            # platform output secrets_catalog_name
manifest_volume_path     = "/Volumes/nominal_credentials/admin/manifest"  # platform output manifest_volume_path
```

- [ ] **Step 10: Validate**

Run: `terraform -chdir=modules/user_unit init -backend=false && terraform -chdir=modules/user_unit validate && terraform -chdir=stacks/users init -backend=false && terraform -chdir=stacks/users validate`
Expected: `Success! The configuration is valid.` twice.

- [ ] **Step 11: Commit**

```bash
git add modules/user_unit stacks/users config/user_mapping.example.yaml
git commit -m "feat: users stack provisioning user units and the units manifest

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 9: End-to-end functional tests (E1–E6) and the sandbox fixture

Runs from an operator machine against a sandbox where both stacks are deployed with the e2e config. Not run in CI.

**Files:**
- Create: `tests/e2e/fixture/main.tf`, `tests/e2e/fixture/outputs.tf`, `tests/e2e/config.example/sources.yaml`,
  `tests/e2e/config.example/user_mapping.yaml`, `tests/e2e/pyproject.toml`, `tests/e2e/README.md`,
  `tests/e2e/helpers.py`, `tests/e2e/conftest.py`, `tests/e2e/test_e2e.py`

**Interfaces:**
- Consumes: platform outputs (`app_url`, `logic_app_name`, `key_vaults`), users stack directory, app routes and form
  fields (`password`, `confirm`, `csrf`, cookie `ncm_csrf`), secret tags, naming (`credential_app.naming`, imported
  by path).
- Produces: nothing for other tasks.

- [ ] **Step 1: Fixture `tests/e2e/fixture/main.tf` and `outputs.tf`** (throwaway PostgreSQL)

```hcl
terraform {
  required_version = ">= 1.11"
  required_providers {
    azurerm = { source = "hashicorp/azurerm", version = ">= 4.40, < 5.0" }
    random  = { source = "hashicorp/random", version = "~> 3.7" }
  }
}

provider "azurerm" {
  features {}
  subscription_id = var.subscription_id
}

variable "subscription_id" { type = string }
variable "resource_group_name" { type = string }
variable "location" { type = string }
variable "server_name" { type = string }
variable "operator_ip" { type = string }

resource "random_password" "admin" {
  length  = 32
  special = false
}

resource "azurerm_postgresql_flexible_server" "this" {
  name                          = var.server_name
  resource_group_name           = var.resource_group_name
  location                      = var.location
  version                       = "16"
  sku_name                      = "B_Standard_B1ms"
  storage_mb                    = 32768
  administrator_login           = "e2eadmin"
  administrator_password        = random_password.admin.result
  public_network_access_enabled = true
  zone                          = "1"
}

# Sandbox only: Databricks serverless reaches the server over its public endpoint.
resource "azurerm_postgresql_flexible_server_firewall_rule" "azure" {
  name             = "allow-azure"
  server_id        = azurerm_postgresql_flexible_server.this.id
  start_ip_address = "0.0.0.0"
  end_ip_address   = "0.0.0.0"
}

resource "azurerm_postgresql_flexible_server_firewall_rule" "operator" {
  name             = "operator"
  server_id        = azurerm_postgresql_flexible_server.this.id
  start_ip_address = var.operator_ip
  end_ip_address   = var.operator_ip
}
```

```hcl
output "host" { value = azurerm_postgresql_flexible_server.this.fqdn }
output "admin_user" { value = "e2eadmin" }
output "admin_password" {
  value     = random_password.admin.result
  sensitive = true
}
```

- [ ] **Step 2: `tests/e2e/config.example/sources.yaml` and `user_mapping.yaml`**

```yaml
sources:
  pg_main:
    display_name: PG main
    connection_type: POSTGRESQL
    key_vault_name: kv-ncm-e2e-main-CHANGE
    password_lifetime_days: 1          # short, so E5 gets a SecretNearExpiry event quickly
    connection_options: { host: CHANGE.postgres.database.azure.com, port: "5432" }
    catalog_options: { database: postgres }
  pg_extra:
    display_name: PG extra
    connection_type: POSTGRESQL
    key_vault_name: kv-ncm-e2e-extra-CHANGE
    password_lifetime_days: 90
    connection_options: { host: CHANGE.postgres.database.azure.com, port: "5432" }
    catalog_options: { database: postgres }
```

```yaml
user_mapping:
  pg_main:
    usera@CHANGE.onmicrosoft.com: e2e_user_a
    userb@CHANGE.onmicrosoft.com: e2e_user_b
  pg_extra:
    usera@CHANGE.onmicrosoft.com: e2e_user_a
```

- [ ] **Step 3: `tests/e2e/pyproject.toml`**

```toml
[project]
name = "ncm-e2e"
version = "0.1.0"
requires-python = ">=3.11"
dependencies = ["pytest>=8", "httpx>=0.27", "databricks-sdk>=0.40", "psycopg[binary]>=3.2", "pyyaml>=6"]

[tool.uv]
package = false

[tool.pytest.ini_options]
markers = ["slow: waits for Key Vault expiry events (up to 60 minutes)"]
```

- [ ] **Step 4: `tests/e2e/helpers.py`**

```python
import json
import re
import subprocess
import sys
import time
from pathlib import Path

import httpx
import psycopg
from databricks.sdk import WorkspaceClient
from databricks.sdk.service.sql import StatementState

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "app"))
from credential_app.naming import derive, object_name  # noqa: E402


def names_for(username: str, source: str, prefix: str = "fed") -> tuple[str, str]:
    n = derive(username)
    return n.secret_name, object_name(prefix, source, n)


class AppClient:
    def __init__(self, base_url: str, token: str):
        self.http = httpx.Client(base_url=base_url, headers={"Authorization": f"Bearer {token}"},
                                 follow_redirects=False, timeout=60)

    def page(self) -> str:
        resp = self.http.get("/")
        resp.raise_for_status()
        return resp.text

    def set_password(self, source: str, password: str, confirm: str | None = None) -> httpx.Response:
        html = self.page()
        csrf = re.search(r'name="csrf" value="([^"]+)"', html)
        token = csrf.group(1) if csrf else self.http.cookies.get("ncm_csrf", "")
        return self.http.post(f"/sources/{source}/password",
                              data={"password": password, "confirm": password if confirm is None else confirm,
                                    "csrf": token})


def sql(ws: WorkspaceClient, warehouse_id: str, statement: str) -> tuple[StatementState, list]:
    res = ws.statement_execution.execute_statement(statement=statement, warehouse_id=warehouse_id,
                                                   wait_timeout="50s")
    while res.status.state in (StatementState.PENDING, StatementState.RUNNING):
        time.sleep(3)
        res = ws.statement_execution.get_statement(res.statement_id)
    rows = res.result.data_array if res.result and res.result.data_array else []
    return res.status.state, rows


def wait_query_ok(ws: WorkspaceClient, warehouse_id: str, statement: str, timeout_s: int = 600) -> list:
    deadline = time.time() + timeout_s
    while True:
        state, rows = sql(ws, warehouse_id, statement)
        if state == StatementState.SUCCEEDED:
            return rows
        if time.time() > deadline:
            raise AssertionError(f"query never succeeded: {statement} (last state {state})")
        time.sleep(20)


def az(*args: str) -> object:
    out = subprocess.run(["az", *args, "-o", "json"], check=True, capture_output=True, text=True).stdout
    return json.loads(out) if out.strip() else None


def latest_version(vault: str, secret: str) -> dict:
    versions = az("keyvault", "secret", "list-versions", "--vault-name", vault, "--name", secret)
    return max(versions, key=lambda v: v["attributes"]["created"])


def tf(stack_dir: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["terraform", f"-chdir={stack_dir}", *args], check=check, capture_output=True,
                          text=True)


def pg_exec(host: str, user: str, password: str, statement: str) -> None:
    with psycopg.connect(host=host, user=user, password=password, dbname="postgres", sslmode="require",
                         autocommit=True) as conn:
        conn.execute(statement)
```

- [ ] **Step 5: `tests/e2e/conftest.py`**

```python
import os
import subprocess
from dataclasses import dataclass
from pathlib import Path

import pytest
from databricks.sdk import WorkspaceClient

from helpers import AppClient, pg_exec


def _env(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        pytest.exit(f"missing environment variable {name} (see tests/e2e/README.md)", returncode=2)
    return value


@dataclass
class Env:
    user_a: str
    user_b: str
    ws_a: WorkspaceClient
    ws_b: WorkspaceClient
    ws_admin: WorkspaceClient
    app_a: AppClient
    app_b: AppClient
    warehouse_id: str
    users_stack: Path
    platform_stack: Path
    mapping_file: Path
    vaults: dict
    pg_host: str
    pg_admin_user: str
    pg_admin_password: str
    resource_group: str
    logic_app: str


def _token(profile: str) -> str:
    out = subprocess.run(["databricks", "auth", "token", "-p", profile, "-o", "json"], check=True,
                         capture_output=True, text=True).stdout
    import json
    return json.loads(out)["access_token"]


@pytest.fixture(scope="session")
def env() -> Env:
    import json
    platform = Path(_env("E2E_PLATFORM_STACK_DIR"))
    outputs = json.loads(subprocess.run(["terraform", f"-chdir={platform}", "output", "-json"], check=True,
                                        capture_output=True, text=True).stdout)
    app_url = outputs["app_url"]["value"]
    e = Env(
        user_a=_env("E2E_USER_A").lower(),
        user_b=_env("E2E_USER_B").lower(),
        ws_a=WorkspaceClient(profile=_env("E2E_PROFILE_A")),
        ws_b=WorkspaceClient(profile=_env("E2E_PROFILE_B")),
        ws_admin=WorkspaceClient(profile=_env("E2E_PROFILE_ADMIN")),
        app_a=AppClient(app_url, _token(_env("E2E_PROFILE_A"))),
        app_b=AppClient(app_url, _token(_env("E2E_PROFILE_B"))),
        warehouse_id=_env("E2E_WAREHOUSE_ID"),
        users_stack=Path(_env("E2E_USERS_STACK_DIR")),
        platform_stack=platform,
        mapping_file=Path(_env("E2E_MAPPING_FILE")),
        vaults=outputs["key_vaults"]["value"],
        pg_host=_env("E2E_PG_HOST"),
        pg_admin_user=_env("E2E_PG_ADMIN_USER"),
        pg_admin_password=_env("E2E_PG_ADMIN_PASSWORD"),
        resource_group=_env("E2E_RESOURCE_GROUP"),
        logic_app=outputs["logic_app_name"]["value"],
    )
    for role in ("e2e_user_a", "e2e_user_b"):
        pg_exec(e.pg_host, e.pg_admin_user, e.pg_admin_password,
                f"DO $$BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '{role}') "
                f"THEN CREATE ROLE {role} LOGIN PASSWORD 'initial-unused'; END IF; END$$")
    pg_exec(e.pg_host, e.pg_admin_user, e.pg_admin_password,
            "CREATE TABLE IF NOT EXISTS public.e2e_probe (id int); "
            "INSERT INTO public.e2e_probe SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM public.e2e_probe); "
            "GRANT SELECT ON public.e2e_probe TO e2e_user_a, e2e_user_b")
    return e
```

- [ ] **Step 6: `tests/e2e/test_e2e.py`** (scenarios run in file order and share state; run the whole file)

```python
import subprocess
import time
from datetime import UTC, datetime, timedelta

import pytest
import yaml
from databricks.sdk.service.sql import StatementState

from helpers import az, latest_version, names_for, pg_exec, sql, tf, wait_query_ok

PW1 = "E2e-first#2026"
PW2 = "Rot ä#2026! "  # space + non-ASCII + trailing space: must be stored exactly as typed


def _catalog(env, user, source):
    return names_for(user, source)[1]


def test_e1_onboarding(env):
    secret_a, catalog_a = names_for(env.user_a, "pg_main")
    assert latest_version(env.vaults["pg_main"], secret_a)["tags"]["status"] == "placeholder"
    page_a = env.app_a.page()
    assert "PG main" in page_a and "PG extra" in page_a and catalog_a in page_a  # header == username
    assert "PG extra" not in env.app_b.page()
    names = [c.name for c in env.ws_a.catalogs.list()]
    assert catalog_a in names and _catalog(env, env.user_b, "pg_main") not in names


def test_e2_first_password(env):
    secret_a, catalog_a = names_for(env.user_a, "pg_main")
    bad = env.app_a.set_password("pg_main", PW1, confirm=PW1 + "x")
    assert bad.status_code == 400
    assert latest_version(env.vaults["pg_main"], secret_a)["tags"]["status"] == "placeholder"

    pg_exec(env.pg_host, env.pg_admin_user, env.pg_admin_password, f"ALTER ROLE e2e_user_a PASSWORD '{PW1}'")
    assert env.app_a.set_password("pg_main", PW1).status_code == 200
    latest = latest_version(env.vaults["pg_main"], secret_a)
    assert latest["tags"]["status"] == "active" and latest["tags"]["owner"] == env.user_a
    assert latest["attributes"]["expires"] is not None

    wait_query_ok(env.ws_a, env.warehouse_id, f"SELECT id FROM {catalog_a}.public.e2e_probe LIMIT 1")

    plan = tf(env.users_stack, "plan", "-detailed-exitcode", "-input=false", check=False)
    assert plan.returncode == 0, plan.stdout + plan.stderr
    for stack in (env.users_stack, env.platform_stack):
        state = tf(stack, "state", "pull").stdout
        assert PW1 not in state, f"password found in state of {stack}"


def test_e3_rotation(env):
    _, catalog_a = names_for(env.user_a, "pg_main")
    escaped = PW2.replace("'", "''")
    pg_exec(env.pg_host, env.pg_admin_user, env.pg_admin_password, f"ALTER ROLE e2e_user_a PASSWORD '{escaped}'")
    assert env.app_a.set_password("pg_main", PW2).status_code == 200
    wait_query_ok(env.ws_a, env.warehouse_id, f"SELECT id FROM {catalog_a}.public.e2e_probe LIMIT 1")


def test_e4_isolation(env):
    secret_a_extra, catalog_a_extra = names_for(env.user_a, "pg_extra")
    before = len(az("keyvault", "secret", "list-versions", "--vault-name", env.vaults["pg_extra"],
                    "--name", secret_a_extra))
    assert env.app_b.set_password("pg_extra", "whatever-1").status_code == 404
    after = len(az("keyvault", "secret", "list-versions", "--vault-name", env.vaults["pg_extra"],
                   "--name", secret_a_extra))
    assert after == before

    _, catalog_a = names_for(env.user_a, "pg_main")
    state, _ = sql(env.ws_b, env.warehouse_id, f"SELECT id FROM {catalog_a}.public.e2e_probe LIMIT 1")
    assert state == StatementState.FAILED

    secret_a, _ = names_for(env.user_a, "pg_main")
    full_name = f"nominal_credentials.pg_main.{secret_a}"
    with pytest.raises(Exception):
        env.ws_b.api_client.do("GET", f"/api/2.1/unity-catalog/secrets/{full_name}",
                               query={"include_value": "true"})


def _runs_since(env, since: datetime) -> list:
    sub = az("account", "show")["id"]
    url = (f"https://management.azure.com/subscriptions/{sub}/resourceGroups/{env.resource_group}/providers/"
           f"Microsoft.Logic/workflows/{env.logic_app}/runs?api-version=2019-05-01")
    runs = az("rest", "--method", "get", "--url", url)["value"]
    return [r for r in runs if datetime.fromisoformat(r["properties"]["startTime"].replace("Z", "+00:00")) >= since]


def _send_email_status(env, run_name: str) -> str:
    sub = az("account", "show")["id"]
    url = (f"https://management.azure.com/subscriptions/{sub}/resourceGroups/{env.resource_group}/providers/"
           f"Microsoft.Logic/workflows/{env.logic_app}/runs/{run_name}/actions/Send_email?api-version=2019-05-01")
    return az("rest", "--method", "get", "--url", url)["properties"]["status"]


@pytest.mark.slow
def test_e5_expiry_notification(env):
    since = datetime.now(UTC) - timedelta(hours=2)
    secret_b, _ = names_for(env.user_b, "pg_main")
    placeholder = latest_version(env.vaults["pg_main"], secret_b)
    assert placeholder["tags"]["status"] == "placeholder"
    expires = (datetime.now(UTC) + timedelta(days=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
    az("keyvault", "secret", "set-attributes", "--id", placeholder["id"], "--expires", expires)

    deadline = time.time() + 3600
    sent, skipped = False, False
    while time.time() < deadline and not (sent and skipped):
        for run in _runs_since(env, since):
            if run["properties"]["status"] != "Succeeded":
                continue
            status = _send_email_status(env, run["name"])
            sent = sent or status == "Succeeded"
            skipped = skipped or status == "Skipped"
        time.sleep(60)
    assert sent, "no reminder email was sent for user A's active secret"
    assert skipped, "the placeholder event did not produce a run with Send_email skipped"
    failed = [r["name"] for r in _runs_since(env, since) if r["properties"]["status"] == "Failed"]
    assert failed == []


def test_e6_offboarding_and_reonboarding(env):
    original = env.mapping_file.read_text()
    secret_a, catalog_a = names_for(env.user_a, "pg_main")
    try:
        doc = yaml.safe_load(original)
        for users in doc["user_mapping"].values():
            for u in list(users):
                if u.lower() == env.user_a:
                    users.pop(u)
        env.mapping_file.write_text(yaml.safe_dump(doc))
        tf(env.users_stack, "apply", "-auto-approve", "-input=false")

        assert catalog_a not in [c.name for c in env.ws_admin.catalogs.list()]
        assert catalog_a not in [c.name for c in env.ws_admin.connections.list()]
        deleted = az("keyvault", "secret", "list-deleted", "--vault-name", env.vaults["pg_main"])
        assert any(d["name"] == secret_a for d in deleted)
        time.sleep(70)  # manifest cache TTL in the app is 60 s
        assert "PG main" not in env.app_a.page()
    finally:
        env.mapping_file.write_text(original)
        tf(env.users_stack, "apply", "-auto-approve", "-input=false")
    assert latest_version(env.vaults["pg_main"], secret_a)["tags"]["status"] == "placeholder"
```

- [ ] **Step 7: `tests/e2e/README.md`**

```markdown
# End-to-end functional tests

Run against a **sandbox** only. They create and delete real objects.

1. Deploy the fixture: `terraform -chdir=tests/e2e/fixture apply` (vars: subscription_id, resource_group_name,
   location, server_name, operator_ip).
2. Copy `tests/e2e/config.example/` to `tests/e2e/config/`, replace every `CHANGE`, and point both stacks at it
   (`sources_file`, `user_mapping_file`). In the platform tfvars set
   `key_vault_network = { default_action = "Allow", ip_rules = [] }` (sandbox only).
3. Apply `stacks/platform` (admin), deploy the app (`databricks apps deploy <app_name> --source-code-path
   <app_source_code_path>`), then apply `stacks/users` as the platform SP.
4. Two Entra test users A and B in the group, each with a Databricks CLI profile (`databricks auth login -p ...`),
   plus an admin profile. The operator's `az login` identity needs Key Vault Secrets Officer on the e2e vaults and
   Reader on the resource group.
5. Export and run:

       export E2E_USER_A=usera@... E2E_USER_B=userb@... E2E_PROFILE_A=a E2E_PROFILE_B=b E2E_PROFILE_ADMIN=admin
       export E2E_WAREHOUSE_ID=... E2E_PLATFORM_STACK_DIR=$PWD/stacks/platform E2E_USERS_STACK_DIR=$PWD/stacks/users
       export E2E_MAPPING_FILE=$PWD/tests/e2e/config/user_mapping.yaml E2E_RESOURCE_GROUP=...
       export E2E_PG_HOST=$(terraform -chdir=tests/e2e/fixture output -raw host) E2E_PG_ADMIN_USER=e2eadmin
       export E2E_PG_ADMIN_PASSWORD=$(terraform -chdir=tests/e2e/fixture output -raw admin_password)
       cd tests/e2e && uv run --python 3.11 pytest -v test_e2e.py            # all, including slow E5
       cd tests/e2e && uv run --python 3.11 pytest -v -m "not slow" test_e2e.py

Scenarios share state and must run in file order.
```

- [ ] **Step 8: Static check of the e2e code**

Run: `cd tests/e2e && uv run --python 3.11 --with ruff ruff check --line-length 120 . && uv run --python 3.11 python -c "import ast,sys;[ast.parse(open(f).read()) for f in ('helpers.py','conftest.py','test_e2e.py')]"`
Expected: `All checks passed!` and no output from the parse check.

- [ ] **Step 9: Deploy to the sandbox and run the suite**

Follow `tests/e2e/README.md` steps 1–5.
Expected: `6 passed`. If a scenario fails, fix the owning module/app task and re-run from the top.

- [ ] **Step 10: Commit**

```bash
git add tests/e2e
git commit -m "test: end-to-end functional scenarios E1-E6 with sandbox fixture

Co-authored-by: Isaac <no-reply@databricks.com>"
```

---

### Task 10: CI, docs and README

**Files:**
- Create: `.github/workflows/ci.yml`, `.tflint.hcl`, `README.md`, `docs/prerequisites.md`, `docs/deployment.md`,
  `docs/operations.md`, `docs/security.md`, `docs/troubleshooting.md`

**Interfaces:**
- Consumes: everything above (commands, outputs, variable names).

- [ ] **Step 1: `.tflint.hcl`**

```hcl
plugin "terraform" {
  enabled = true
  preset  = "recommended"
}

plugin "azurerm" {
  enabled = true
  version = "0.28.0"
  source  = "github.com/terraform-linters/tflint-ruleset-azurerm"
}
```

- [ ] **Step 2: `.github/workflows/ci.yml`**

```yaml
name: ci
on:
  pull_request:
  push:
    branches: [main]
permissions:
  contents: read
jobs:
  terraform:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: hashicorp/setup-terraform@v3
        with: { terraform_version: "1.11.4" }
      - uses: terraform-linters/setup-tflint@v4
      - run: terraform fmt -check -recursive
      - name: validate
        run: |
          for d in modules/* stacks/*; do
            terraform -chdir="$d" init -backend=false -input=false >/dev/null
            terraform -chdir="$d" validate
          done
      - run: tflint --init && tflint --recursive --config "$PWD/.tflint.hcl"
      - name: unit tests (naming parity, unit selection)
        run: |
          terraform -chdir=modules/naming test
          terraform -chdir=modules/unit_selection test
  app:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: astral-sh/setup-uv@v5
      - run: cd app && uv run --python 3.11 ruff check . && uv run --python 3.11 pytest -v
  secrets:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }
      - uses: gitleaks/gitleaks-action@v2
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

- [ ] **Step 3: `docs/prerequisites.md`** — copy Section 8 of the spec verbatim, then add:
  - The Terraform runner for `stacks/users` needs data-plane network access to the vaults (placeholders).
  - Unity Catalog must reach each vault (serverless NCC private endpoint or the Key Vault firewall settings that
    the customer's network policy allows).
  - Users must query from **serverless or standard access mode** compute (dedicated compute requires owning the
    connection).
  - Admin running `stacks/platform`: Owner (or User Access Administrator + Contributor) on the resource group,
    Entra rights to create app registrations, Databricks account admin + metastore admin. No Microsoft Graph
    permission is needed: group membership is read from the Databricks account group.

- [ ] **Step 4: `docs/deployment.md`** — numbered steps:
  1. Copy `config/*.example.yaml` to `config/*.yaml` and edit.
  2. `terraform -chdir=stacks/platform init` (with the customer's backend) and `apply` as admin.
  3. `databricks apps deploy <app_name> --source-code-path <app_source_code_path>` (platform outputs); repeat
     after every app code change.
  4. Fill `stacks/users/terraform.tfvars` from platform outputs; run `init` + `apply` as the platform SP
     (env: `ARM_CLIENT_ID`, `ARM_TENANT_ID`, `ARM_USE_OIDC=true` in CI, or `ARM_CLIENT_SECRET`; `DATABRICKS_HOST`).
  5. Schedule `stacks/users` apply in CI (e.g. hourly) or run it after each group/mapping change.
  6. Optional custom sender domain: set `notifier_custom_domain`, then complete DNS verification in the ACS
     portal.

- [ ] **Step 5: `docs/operations.md`** — onboarding (add to group + mapping, apply), password change flow for
  users, offboarding, DB username change (in-place update), writer SP secret rotation (automatic every 180 days on
  platform apply; redeploy the app afterwards), reading `unmapped_users` / `mapped_but_not_in_group`, and the
  audit query from the spec (`system.access.audit`, `action_name LIKE '%Secret%'`).

- [ ] **Step 6: `docs/security.md`** — trust boundaries table from spec Section 4.1, plus:
  - Platform SP is the most sensitive identity (holds `READ SECRET` as connection owner; Key Vault Secrets
    Officer); use OIDC federation; never for humans.
  - Writer SP can overwrite but never read passwords (agreed priority: reading is the critical control).
  - App code lives in the deployer's home folder; only admins may have `CAN_MANAGE` on the app. Anyone able to
    modify the code could capture typed passwords.
  - Terraform state holds the writer SP client secret and the Logic App callback URL, never user passwords
    (verified by E2): protect the state backend.
  - Key Vault `exp` is informational for reads: an expired secret still works until the DB password expires.

- [ ] **Step 7: `docs/troubleshooting.md`** — "secret not found" on connection create (UC import, network to the
  vault), app shows "no sources" (identity header ≠ username → set `identity_header`), 403 from the app (writer
  role assignment / propagation delay), no reminder emails (Logic App run history, ACS role, sender domain),
  queries fail after rotation (DB password not changed first, or refresh not yet happened).

- [ ] **Step 8: `README.md`** — sections: what it is (Section 1 of the spec, generic wording), Mermaid architecture
  (copy from spec Section 3), quickstart (link `docs/deployment.md`), user unit concept, limits (spec Section 9),
  security model (link `docs/security.md`), testing (lean unit tests + `tests/e2e`), license (MIT).

- [ ] **Step 9: Final checks**

Run: `terraform fmt -check -recursive && (cd app && uv run --python 3.11 ruff check . && uv run --python 3.11 pytest -v) && terraform -chdir=modules/naming test && terraform -chdir=modules/unit_selection test && git grep -niE "$NCM_FORBIDDEN_TERMS" || true`
(`NCM_FORBIDDEN_TERMS` is a `|`-separated list of customer names the operator exports locally; it is never committed.)
Expected: fmt clean, `2 passed`, both terraform tests pass, and the grep prints nothing.

- [ ] **Step 10: Commit**

```bash
git add .github .tflint.hcl README.md docs/prerequisites.md docs/deployment.md docs/operations.md docs/security.md docs/troubleshooting.md
git commit -m "docs: README, deployment, operations, security and CI

Co-authored-by: Isaac <no-reply@databricks.com>"
```
