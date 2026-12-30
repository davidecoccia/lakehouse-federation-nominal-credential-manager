import json
import logging
import secrets as pysecrets
import time
from collections import defaultdict, deque
from pathlib import Path

from fastapi import FastAPI, Form, Request
from fastapi.responses import PlainTextResponse
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates

from . import strings
from .config import AppConfig
from .manifest import ManifestStore
from .vault import VaultPermissionError, VaultUnavailableError, VaultWriter

CSRF_COOKIE = "ncm_csrf"
MANAGED_BY = "nominal-credential-manager"
audit_log = logging.getLogger("credential_app.audit")
templates = Jinja2Templates(directory=str(Path(__file__).parent / "templates"))
STATIC_DIR = Path(__file__).parent / "static"


def create_app(config: AppConfig, manifest: ManifestStore, vault: VaultWriter) -> FastAPI:
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    app.mount("/static", StaticFiles(directory=STATIC_DIR), name="static")
    recent_writes: dict[str, deque[float]] = defaultdict(deque)

    def current_user(request: Request) -> str | None:
        value = request.headers.get(config.identity_header)
        if value and value.strip():
            return value.strip().lower()
        return config.dev_user

    def rate_limited(user: str) -> bool:
        window = recent_writes[user]
        cutoff = time.monotonic() - 60
        while window and window[0] < cutoff:
            window.popleft()
        if len(window) >= config.writes_per_minute:
            return True
        window.append(time.monotonic())
        return False

    def audit(user: str, source: str, secret_name: str, result: str) -> None:
        audit_log.info(json.dumps({"event": "set_password", "user": user, "source": source,
                                   "secret_name": secret_name, "result": result}))

    def status(source_uri: str, secret_name: str) -> dict[str, str]:
        """Tag for the source card: kind picks the colour (positive, neutral, warning)."""
        try:
            meta = vault.latest_metadata(source_uri, secret_name)
        except (VaultPermissionError, VaultUnavailableError):
            return {"kind": "warning", "text": strings.STATUS_UNKNOWN}
        if meta is None or meta.status != "active":
            return {"kind": "neutral", "text": strings.NOT_SET}
        updated = meta.updated_on.date().isoformat() if meta.updated_on else "-"
        return {"kind": "positive", "text": strings.SET_ON.format(updated=updated)}

    def render(request: Request, user: str, status_code: int = 200,
               message: str | None = None, error: str | None = None):
        rows = []
        for unit in manifest.units_for(user):
            src = config.sources.get(unit.source)
            if src is None:
                continue
            rows.append({"source": unit.source, "display_name": src.display_name, "catalog": unit.catalog,
                         "status": status(src.vault_uri, unit.secret_name)})
        token = request.cookies.get(CSRF_COOKIE) or pysecrets.token_urlsafe(32)
        response = templates.TemplateResponse(
            request, "index.html",
            {"s": strings, "user": user, "rows": rows, "csrf": token, "max_len": config.max_password_length,
             "message": message, "error": error},
            status_code=status_code)
        response.set_cookie(CSRF_COOKIE, token, httponly=True, secure=True, samesite="strict")
        return response

    @app.middleware("http")
    async def no_store(request: Request, call_next):
        response = await call_next(request)
        response.headers["Cache-Control"] = "no-store"
        return response

    @app.get("/healthz")
    def healthz():
        return PlainTextResponse("ok")

    @app.get("/")
    def index(request: Request):
        user = current_user(request)
        if not user:
            return PlainTextResponse(strings.UNAUTHENTICATED, status_code=401)
        return render(request, user)

    @app.post("/sources/{source}/password")
    def set_password(request: Request, source: str, password: str = Form(""), confirm: str = Form(""),
                     csrf: str = Form("")):
        user = current_user(request)
        if not user:
            return PlainTextResponse(strings.UNAUTHENTICATED, status_code=401)
        cookie = request.cookies.get(CSRF_COOKIE)
        if not cookie or not pysecrets.compare_digest(cookie, csrf):
            return PlainTextResponse(strings.CSRF_FAILED, status_code=403)
        unit = next((u for u in manifest.units_for(user) if u.source == source), None)
        src = config.sources.get(source)
        if unit is None or src is None:
            return PlainTextResponse(strings.NOT_FOUND, status_code=404)
        if password != confirm:
            return render(request, user, 400, error=strings.MISMATCH)
        if not password or len(password) > config.max_password_length:
            return render(request, user, 400, error=strings.INVALID_LENGTH.format(max=config.max_password_length))
        if rate_limited(user):
            return render(request, user, 429, error=strings.RATE_LIMITED)
        tags = {"owner": user, "source": source, "status": "active", "managed-by": MANAGED_BY}
        try:
            vault.set_password(src.vault_uri, unit.secret_name, password, tags)
        except VaultPermissionError:
            audit(user, source, unit.secret_name, "denied")
            return render(request, user, 502, error=strings.CONFIG_PROBLEM)
        except VaultUnavailableError:
            audit(user, source, unit.secret_name, "unavailable")
            return render(request, user, 503, error=strings.UNAVAILABLE)
        audit(user, source, unit.secret_name, "ok")
        return render(request, user, 200, message=strings.SAVED.format(source=src.display_name))

    return app
