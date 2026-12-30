import time
from datetime import UTC, datetime

import pytest
import yaml
from databricks.sdk.errors import DatabricksError
from databricks.sdk.service.sql import StatementState

from helpers import az, az_kv, latest_version, names_for, pg_exec, sql, tf, wait_query_ok

PW1 = "E2e-first#2026"
PW2 = "Rot ä#2026! "  # space + non-ASCII + trailing space: must be stored exactly as typed


def test_e1_onboarding(env):
    secret_a, catalog_a = names_for(env.user_a, "pg_main")
    assert latest_version(env.vaults["pg_main"], secret_a)["tags"]["status"] == "placeholder"
    deadline = time.time() + 120  # the app caches the manifest for 60 s after a users-stack apply
    while "PG main" not in (page_a := env.app_a.page()) and time.time() < deadline:
        time.sleep(10)
    assert "PG main" in page_a and "PG extra" in page_a and catalog_a in page_a  # header == username
    assert "PG extra" not in env.app_b.page()
    assert catalog_a in [c.name for c in env.ws_a.catalogs.list()]
    # Isolation is checked on effective privileges, not on catalog listing: a metastore admin lists every catalog,
    # and in a sandbox whose metastore is owned by `account users` every test identity is one.
    assert _effective(env, catalog_a, env.user_a) >= {"USE_CATALOG", "USE_SCHEMA", "SELECT"}
    assert _effective(env, catalog_a, env.user_b) == set()
    # User catalogs and the secrets catalog are bound to the approved workspaces only.
    workspace_id = env.ws_admin.get_workspace_id()
    for catalog in (catalog_a, env.secrets_catalog):
        assert env.ws_admin.catalogs.get(catalog).isolation_mode.value == "ISOLATED", catalog
        bound = env.ws_admin.workspace_bindings.get(catalog).workspaces or []
        assert workspace_id in bound, catalog


def _effective(env, catalog: str, principal: str) -> set[str]:
    resp = env.ws_admin.api_client.do("GET", f"/api/2.1/unity-catalog/effective-permissions/catalog/{catalog}",
                                      query={"principal": principal})
    return {p["privilege"] for a in resp.get("privilege_assignments", []) for p in a.get("privileges", [])}


def test_e2_first_password(env):
    secret_a, catalog_a = names_for(env.user_a, "pg_main")
    bad = env.app_a.set_password("pg_main", PW1, confirm=PW1 + "x")
    assert bad.status_code == 400
    assert latest_version(env.vaults["pg_main"], secret_a)["tags"]["status"] == "placeholder"

    pg_exec(env.pg_host, env.pg_admin_user, env.pg_admin_password, f"ALTER ROLE e2e_user_a PASSWORD '{PW1}'")
    assert env.app_a.set_password("pg_main", PW1).status_code == 200
    latest = latest_version(env.vaults["pg_main"], secret_a)
    assert latest["tags"]["status"] == "active" and latest["tags"]["owner"] == env.user_a

    wait_query_ok(env.ws_a, env.warehouse_id, f"SELECT id FROM {catalog_a}.public.e2e_probe LIMIT 1")

    plan = tf(env.users_stack, "plan", "-detailed-exitcode", "-input=false", check=False)
    assert plan.returncode == 0, plan.stdout + plan.stderr
    _assert_password_not_in_state(env, PW1)


def _assert_password_not_in_state(env, password: str) -> None:
    # A refresh-only apply writes state while the real password is current, so a leak would show up here.
    tf(env.users_stack, "apply", "-refresh-only", "-auto-approve", "-input=false")
    for stack in (env.users_stack, env.platform_stack):
        state = tf(stack, "state", "pull").stdout
        assert password not in state, f"password found in state of {stack}"


def test_e3_rotation(env):
    _, catalog_a = names_for(env.user_a, "pg_main")
    escaped = PW2.replace("'", "''")
    pg_exec(env.pg_host, env.pg_admin_user, env.pg_admin_password, f"ALTER ROLE e2e_user_a PASSWORD '{escaped}'")
    assert env.app_a.set_password("pg_main", PW2).status_code == 200
    # The warehouse cached PW1 in E2 and keeps it until restart (docs/operations.md, running compute).
    env.ws_admin.warehouses.stop_and_wait(env.warehouse_id)
    env.ws_admin.warehouses.start_and_wait(env.warehouse_id)
    wait_query_ok(env.ws_a, env.warehouse_id, f"SELECT id FROM {catalog_a}.public.e2e_probe LIMIT 1")
    _assert_password_not_in_state(env, PW2)


def test_e4_isolation(env):
    secret_a_extra, _ = names_for(env.user_a, "pg_extra")
    before = len(az_kv("list-versions", "--vault-name", env.vaults["pg_extra"],
                    "--name", secret_a_extra))
    assert env.app_b.set_password("pg_extra", "whatever-1").status_code == 404
    after = len(az_kv("list-versions", "--vault-name", env.vaults["pg_extra"],
                   "--name", secret_a_extra))
    assert after == before

    _, catalog_a = names_for(env.user_a, "pg_main")
    state, _ = sql(env.ws_b, env.warehouse_id, f"SELECT id FROM {catalog_a}.public.e2e_probe LIMIT 1")
    assert state == StatementState.FAILED

    secret_a, _ = names_for(env.user_a, "pg_main")
    full_name = f"{env.secrets_catalog}.pg_main.{secret_a}"
    with pytest.raises(DatabricksError):
        env.ws_b.api_client.do("GET", f"/api/2.1/unity-catalog/secrets/{full_name}",
                               query={"include_value": "true"})


def _runs_since(env, since: datetime) -> list:
    sub = az("account", "show")["id"]
    url = (f"https://management.azure.com/subscriptions/{sub}/resourceGroups/{env.resource_group}/providers/"
           f"Microsoft.Logic/workflows/{env.logic_app}/runs?api-version=2019-05-01")
    runs = az("rest", "--method", "get", "--url", url)["value"]
    return [r for r in runs if datetime.fromisoformat(r["properties"]["startTime"]) >= since]


def _send_email_status(env, run_name: str) -> str:
    sub = az("account", "show")["id"]
    url = (f"https://management.azure.com/subscriptions/{sub}/resourceGroups/{env.resource_group}/providers/"
           f"Microsoft.Logic/workflows/{env.logic_app}/runs/{run_name}/actions/Send_email?api-version=2019-05-01")
    return az("rest", "--method", "get", "--url", url)["properties"]["status"]


def test_e5_offboarding_reonboarding_and_welcome_email(env):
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
        # Key Vault's deleted-secrets list is eventually consistent: a secret deleted at the end of the apply can
        # take a few seconds to appear in it.
        deadline = time.time() + 60
        while not (soft_deleted := any(d["name"] == secret_a
                                       for d in az_kv("list-deleted", "--vault-name", env.vaults["pg_main"]))):
            if time.time() > deadline:
                break
            time.sleep(5)
        assert soft_deleted
        time.sleep(70)  # manifest cache TTL in the app is 60 s
        assert "PG main" not in env.app_a.page()
    finally:
        env.mapping_file.write_text(original)
        reonboarded = datetime.now(UTC)
        tf(env.users_stack, "apply", "-auto-approve", "-input=false")
    assert latest_version(env.vaults["pg_main"], secret_a)["tags"]["status"] == "placeholder"

    # The new placeholder versions fire SecretNewVersionCreated; the Logic App sends A a welcome email.
    deadline = time.time() + 900
    sent = False
    while time.time() < deadline and not sent:
        runs = [r for r in _runs_since(env, reonboarded) if r["properties"]["status"] == "Succeeded"]
        sent = any(_send_email_status(env, r["name"]) == "Succeeded" for r in runs)
        if not sent:
            time.sleep(30)
    assert sent, "no welcome email was sent after re-onboarding"
    failed = [r["name"] for r in _runs_since(env, reonboarded) if r["properties"]["status"] == "Failed"]
    assert failed == []
