import json
import os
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
from credential_app.naming import derive, object_name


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


def az(*args: str, env: dict[str, str] | None = None) -> object:
    out = subprocess.run(["az", *args, "-o", "json"], check=True, capture_output=True, text=True, env=env).stdout
    return json.loads(out) if out.strip() else None


def az_kv(*args: str) -> object:
    """Key Vault data-plane calls run as the stacks' operator (the platform SP), which holds Secrets Officer."""
    return az("keyvault", "secret", *args, env=_stack_env())


def latest_version(vault: str, secret: str) -> dict:
    versions = az_kv("list-versions", "--vault-name", vault, "--name", secret)
    return max(versions, key=lambda v: v["attributes"]["created"])


def _stack_env() -> dict[str, str]:
    """Environment for Terraform runs: E2E_STACK_ENV_FILE (KEY=VALUE lines) holds the platform SP credentials."""
    env = dict(os.environ)
    env_file = os.environ.get("E2E_STACK_ENV_FILE")
    if env_file:
        for line in Path(env_file).read_text().splitlines():
            if line.strip() and not line.lstrip().startswith("#"):
                key, _, value = line.partition("=")
                env[key.strip()] = value.strip()
    return env


def tf(stack_dir: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    return subprocess.run(["terraform", f"-chdir={stack_dir}", *args], check=check, capture_output=True,
                          text=True, env=_stack_env())


def pg_exec(host: str, user: str, password: str, statement: str) -> None:
    with psycopg.connect(host=host, user=user, password=password, dbname="postgres", sslmode="require",
                         autocommit=True) as conn:
        conn.execute(statement)
