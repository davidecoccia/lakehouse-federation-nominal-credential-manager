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
