import json
import os
from dataclasses import dataclass, field


@dataclass(frozen=True)
class SourceConfig:
    name: str
    display_name: str
    vault_uri: str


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
        name: SourceConfig(name, s["display_name"], s["vault_uri"])
        for name, s in raw["sources"].items()
    }
    dev_mode = os.environ.get("NCM_DEV_MODE") == "1"
    # Databricks Apps sets DATABRICKS_APP_NAME in every app: the fixed dev identity must never run there.
    if dev_mode and os.environ.get("DATABRICKS_APP_NAME"):
        raise RuntimeError("NCM_DEV_MODE is for local development only; it is refused inside Databricks Apps.")
    dev_user = os.environ.get("NCM_DEV_USER") if dev_mode else None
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
