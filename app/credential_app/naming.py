"""Name derivation shared with Terraform (modules/naming). Keep both in sync via tests/vectors."""

import hashlib
import re
from dataclasses import dataclass


@dataclass(frozen=True)
class Names:
    secret_name: str
    user_slug: str
    hash6: str


def derive(username: str) -> Names:
    normalized = username.strip().lower()
    digest = hashlib.sha256(normalized.encode("utf-8")).hexdigest()
    slug = re.sub(r"[^a-z0-9]+", "_", normalized.split("@")[0]).strip("_")[:30].strip("_") or "user"
    return Names(secret_name=f"u-{digest[:40]}", user_slug=slug, hash6=digest[:6])


def object_name(prefix: str, source: str, names: Names) -> str:
    return f"{prefix}_{source}_{names.user_slug}_{names.hash6}"
