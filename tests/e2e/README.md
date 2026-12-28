# End-to-end functional tests

Run against a **sandbox** only. They create and delete real objects. Local files with real values go in
`tests/e2e/config/` (git-ignored): never commit subscription IDs, hostnames of real environments or secrets.

## 1. Sandbox environment (optional)

If you have no sandbox workspace, `tests/e2e/sandbox` creates one: resource group, Log Analytics, an Azure
Databricks Premium workspace, a workspace group standing in for the Entra-synced users group, test user A (an
existing user, usually you) added to it, and test user B as a service principal with an OAuth secret.

    terraform -chdir=tests/e2e/sandbox init
    terraform -chdir=tests/e2e/sandbox apply -var-file=../config/sandbox.tfvars   # subscription_id, name_prefix, user_a

The workspace must be attached to a Unity Catalog metastore. If the metastore has no root storage, pass a
`secrets_catalog_storage_root` to the platform stack (for example a path under the workspace's own external
location).

## 2. Test database

`tests/e2e/fixture` creates a throwaway Azure Database for PostgreSQL flexible server. Its firewall allows the
operator IP and the region's Databricks serverless **outbound** prefixes, taken from
<https://www.databricks.com/networking/v1/ip-ranges.json>.

    terraform -chdir=tests/e2e/fixture init
    terraform -chdir=tests/e2e/fixture apply -var-file=../config/fixture.tfvars
    # subscription_id, resource_group_name, location, server_name, operator_cidr, serverless_cidrs

## 3. Deploy both stacks with the e2e configuration

1. Copy `tests/e2e/config.example/` to `tests/e2e/config/` and replace every `CHANGE` (vault names, PostgreSQL
   host, usernames; for a service principal user B use its application ID as the username).
2. Platform stack (as admin), with `sources_file` pointing at `tests/e2e/config/sources.yaml` and, sandbox only,
   `key_vault_network = { default_action = "Allow", ip_rules = [] }`, `key_vault_purge_protection = false` and
   `platform_sp_workspace_admin = true`.
3. Deploy the app: `databricks apps deploy <app_name> --source-code-path <app_source_code_path>`.
4. Users stack **as the platform SP**, with `sources_file` and `user_mapping_file` pointing at
   `tests/e2e/config/`, and `include_service_principals = true` when user B is a service principal.

## 4. Identities for the suite

- Databricks CLI profiles for A, B and an admin. User B's profile uses `client_id` / `client_secret` (sandbox
  outputs `user_b_application_id`, `user_b_secret`). Put them in a config file under `tests/e2e/config/` and
  export `DATABRICKS_CONFIG_FILE` to keep them out of `~/.databrickscfg`.
- The operator's `az login` identity needs Key Vault Secrets Officer on the e2e vaults and Reader on the resource
  group (the suite reads secret metadata, sets an expiry and reads Logic App runs).
- The users-stack commands run by E2 and E6 run as the platform SP: put its `ARM_*` / `DATABRICKS_*` variables and
  an `AZURE_CONFIG_DIR` (a separate Azure CLI profile logged in as the platform SP with
  `az login --service-principal`) in a `KEY=VALUE` file under `tests/e2e/config/`, and export `E2E_STACK_ENV_FILE`
  with its path. The suite's own `az` calls keep using the operator's default Azure CLI profile.

## 5. Run

    export E2E_USER_A=usera@... E2E_USER_B=<user B username> E2E_PROFILE_A=a E2E_PROFILE_B=b E2E_PROFILE_ADMIN=admin
    export E2E_WAREHOUSE_ID=... E2E_PLATFORM_STACK_DIR=$PWD/stacks/platform E2E_USERS_STACK_DIR=$PWD/stacks/users
    export E2E_MAPPING_FILE=$PWD/tests/e2e/config/user_mapping.yaml E2E_RESOURCE_GROUP=...
    export E2E_PG_HOST=$(terraform -chdir=tests/e2e/fixture output -raw host) E2E_PG_ADMIN_USER=e2eadmin
    export E2E_PG_ADMIN_PASSWORD=$(terraform -chdir=tests/e2e/fixture output -raw admin_password)
    cd tests/e2e && uv run --python 3.11 pytest -v test_e2e.py                 # all, including slow E5
    cd tests/e2e && uv run --python 3.11 pytest -v -m "not slow" test_e2e.py

Scenarios share state and must run in file order.

## 6. Tear down

Destroy `stacks/users`, then `stacks/platform`, then the fixture and the sandbox.
