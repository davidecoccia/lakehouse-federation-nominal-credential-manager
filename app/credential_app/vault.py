import logging
from dataclasses import dataclass
from datetime import datetime
from typing import Protocol

from azure.core.exceptions import AzureError, HttpResponseError, ResourceNotFoundError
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


log = logging.getLogger("credential_app.vault")


def _translate(exc: HttpResponseError) -> Exception:
    # Status and Key Vault error code only: never the request, which carries the password.
    code = getattr(getattr(exc, "error", None), "code", None)
    log.warning("key vault call failed: status=%s code=%s", exc.status_code, code)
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
        except AzureError as exc:  # connection errors and timeouts
            log.warning("key vault unreachable: %s", type(exc).__name__)
            raise VaultUnavailableError("network") from None

    def latest_metadata(self, vault_uri, secret_name):
        try:
            versions = [p for p in self._client(vault_uri).list_properties_of_secret_versions(secret_name)
                        if p.enabled]
        except ResourceNotFoundError:
            return None
        except HttpResponseError as exc:
            raise _translate(exc) from None
        except AzureError as exc:  # connection errors and timeouts
            log.warning("key vault unreachable: %s", type(exc).__name__)
            raise VaultUnavailableError("network") from None
        if not versions:
            return None
        latest = max(versions, key=lambda p: p.created_on)
        return SecretStatus((latest.tags or {}).get("status", "unknown"),
                            latest.updated_on or latest.created_on, latest.expires_on)
