# Lakehouse Federation nominal credential manager

Let each person query external databases (Oracle, Teradata, PostgreSQL, SQL Server, or any Lakehouse Federation
source that authenticates with user + password) through Unity Catalog **with their own named database account**,
so that sessions and audit on the source database stay per person, while:

- the password lives **only** in Azure Key Vault and reaches Unity Catalog as an
  [external (Key Vault-backed) Unity Catalog secret](https://learn.microsoft.com/en-us/azure/databricks/security/secrets/external-secrets);
- users cannot read any password from Databricks, not even their own; the few identities that technically can
  are listed in [docs/security.md](docs/security.md#trust-boundaries);
- each user sets their own password in a small self-service Databricks App, which can set secrets but never read
  them;
- users get an email with the app link when they are onboarded;
- per-user objects are created and removed by Terraform from a group and a mapping file.

This is a reference implementation for customers to deploy in their own Azure and Azure Databricks environment.
It assumes that environment is already secure: see [docs/prerequisites.md](docs/prerequisites.md).

## Architecture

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

- `stacks/platform` (applied rarely, by an admin): per source a Key Vault, a read-only service credential, a Unity
  Catalog Key Vault connection and a Key Vault-backed secret schema; the Credential App and its writer SP; the
  notifier for the welcome email (Event Grid, Logic App, Azure Communication Services Email); audit logs to Log
  Analytics.
- `stacks/users` (applied on every group or mapping change, as the platform SP): one **user unit** per user per
  source.

## User unit

For one user on one source: exactly **one secret + one connection + one catalog** (plus grants). A user gets a
unit for a source if they are in the users group (an Entra group synced to the Databricks account) **and** have an
entry for that source in `config/user_mapping.yaml`. The database username always comes from the mapping; users
never choose it.

## Quickstart

See [docs/deployment.md](docs/deployment.md). Day-to-day tasks are in [docs/operations.md](docs/operations.md) and
common problems in [docs/troubleshooting.md](docs/troubleshooting.md).

## Limits

- Up to 1,000 secrets per Unity Catalog schema, so up to 1,000 users per source.
- Up to 10,000 secrets per metastore, so users × sources ≤ 10,000 (minus other secrets in the metastore).
- Every runtime read goes to Key Vault (latency, Key Vault transaction cost).
- Unity Catalog imports new external secrets asynchronously.
- Users must query from serverless or standard access mode compute.

## Security model

See [docs/security.md](docs/security.md). In short: only the platform SP (connection owner) can read passwords
through Unity Catalog; the app's writer SP can only set secrets and read their metadata; real passwords never
enter Terraform state, logs or app responses.

## Testing

- Three unit tests only: naming parity between the app and Terraform (`tests/vectors/secret_names.json`), unit
  selection (`modules/unit_selection`), and the app ownership rule (`app/tests/test_ownership.py`). CI also runs
  `terraform fmt/validate`, `tflint`, `ruff` and `gitleaks`.
- Six end-to-end functional scenarios run against a sandbox deployment: see [tests/e2e/README.md](tests/e2e/README.md).

## License

MIT, see [LICENSE](LICENSE).
