import os
import subprocess
from dataclasses import dataclass
from pathlib import Path

import httpx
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
    secrets_catalog: str


def _token(ws: WorkspaceClient) -> str:
    """Databricks OAuth token for calling the app. Apps reject Entra ID tokens and PATs, so an Entra token
    (for example from an azure-cli profile) is exchanged at the workspace token endpoint."""
    token = ws.config.authenticate()["Authorization"].removeprefix("Bearer ")
    if ws.config.auth_type in ("oauth-m2m", "databricks-cli", "external-browser"):
        return token
    resp = httpx.post(f"{ws.config.host}/oidc/v1/token", timeout=30, data={
        "grant_type": "urn:ietf:params:oauth:grant-type:token-exchange",
        "subject_token": token,
        "subject_token_type": "urn:ietf:params:oauth:token-type:jwt",
        "scope": "all-apis",
    })
    resp.raise_for_status()
    return resp.json()["access_token"]


@pytest.fixture(scope="session")
def env() -> Env:
    import json
    platform = Path(_env("E2E_PLATFORM_STACK_DIR"))
    outputs = json.loads(subprocess.run(["terraform", f"-chdir={platform}", "output", "-json"], check=True,
                                        capture_output=True, text=True).stdout)
    app_url = outputs["app_url"]["value"]
    ws_a = WorkspaceClient(profile=_env("E2E_PROFILE_A"))
    ws_b = WorkspaceClient(profile=_env("E2E_PROFILE_B"))
    e = Env(
        user_a=_env("E2E_USER_A").lower(),
        user_b=_env("E2E_USER_B").lower(),
        ws_a=ws_a,
        ws_b=ws_b,
        ws_admin=WorkspaceClient(profile=_env("E2E_PROFILE_ADMIN")),
        app_a=AppClient(app_url, _token(ws_a)),
        app_b=AppClient(app_url, _token(ws_b)),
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
        secrets_catalog=outputs["secrets_catalog_name"]["value"],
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
