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
