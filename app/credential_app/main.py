import logging
import os
from pathlib import Path

from azure.identity import ClientSecretCredential
from databricks.sdk import WorkspaceClient
from databricks.sdk.errors import NotFound

from .config import load_config
from .manifest import ManifestStore
from .vault import AzureVaultWriter
from .web import create_app

logging.basicConfig(level=logging.INFO, format="%(message)s")
# The Azure SDK logs every HTTP request at INFO; keep only warnings. Request bodies are never logged anywhere.
logging.getLogger("azure").setLevel(logging.WARNING)
config = load_config(os.environ.get("NCM_CONFIG", str(Path(__file__).resolve().parent.parent / "config.json")))
credential = ClientSecretCredential(config.tenant_id, config.writer_client_id, os.environ["WRITER_CLIENT_SECRET"])
workspace = WorkspaceClient()


def _load_manifest() -> bytes:
    try:
        return workspace.files.download(config.manifest_path).contents.read()
    except NotFound:  # the users stack has not run yet: nobody has units
        return b'{"version": 1, "users": {}}'


manifest = ManifestStore(_load_manifest)
app = create_app(config, manifest, AzureVaultWriter(credential))
