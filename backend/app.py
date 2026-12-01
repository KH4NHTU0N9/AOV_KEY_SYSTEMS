# backend/app.py
import hmac
import os
import threading
import time
from collections import defaultdict, deque
from contextlib import asynccontextmanager
from pathlib import Path
from urllib.parse import urlparse

import httpx
from fastapi import Depends, FastAPI, Header, HTTPException, Query, Request
from fastapi.responses import FileResponse, JSONResponse, Response
from pydantic import BaseModel, Field

import crypto
import db
from config import (
    get_admin_token,
    get_trusted_proxy_ips,
    trust_cf_connecting_ip,
    trust_proxy_headers,
)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    db.init_db()
    crypto.ensure_keypair()
    token = get_admin_token()
    hint = f"{token[:4]}...{token[-4:]}" if len(token) > 8 else "***"
    print(f"[KeyAuth] Server ready. Admin token loaded (len={len(token)}, hint={hint})")
    _app.state.getkey_client = httpx.AsyncClient(timeout=20.0, follow_redirects=False)
    _app.state.getkey_client_cls = httpx.AsyncClient
    try:
        yield
    finally:
        client = getattr(_app.state, "getkey_client", None)
        if client is not None and hasattr(client, "aclose"):
            await client.aclose()
        _app.state.getkey_client = None
        _app.state.getkey_client_cls = None


app = FastAPI(title="KeyAuth Licensing Server", version="1.0.0", lifespan=lifespan)
STATIC_DIR = Path(__file__).resolve().parent / "static"


@app.middleware("http")
async def security_headers_middleware(request: Request, call_next):
    response = await call_next(request)
    response.headers.setdefault("X-Content-Type-Options", "nosniff")
    response.headers.setdefault("X-Frame-Options", "DENY")
    response.headers.setdefault("Referrer-Policy", "no-referrer")
    if request.url.path.startswith("/api/admin"):
        response.headers["Cache-Control"] = "no-store"
    return response


class VerifyRequest(BaseModel):
    key: str = Field(..., min_length=3, max_length=128)
    device_id: str = Field(..., min_length=4, max_length=128)
    nonce: str = Field(..., min_length=4, max_length=128)
    app_version: str = Field(default="1.0.0", max_length=32)


class CreateKeysRequest(BaseModel):
    count: int = Field(default=1, ge=1, le=100)
    prefix: str = Field(default="KTAOV", min_length=1, max_length=16)
    duration_hours: int = Field(default=720, ge=1, le=87600)
    max_devices: int = Field(default=1, ge=1, le=20)
    note: str = Field(default="", max_length=200)
    activate_on_first_use: bool = Field(default=True)
    initial_device_id: str = Field(default="", max_length=128)


class BanRequest(BaseModel):
    reason: str = Field(default="Revoked by administrator", max_length=200)


class ExtendRequest(BaseModel):
    extra_hours: int = Field(..., ge=1, le=87600)


_RATE_LOCK = threading.Lock()
_RATE_BUCKETS: dict[str, deque[float]] = defaultdict(deque)
_RATE_LAST_PRUNE: float = 0.0
_RATE_PRUNE_INTERVAL_SEC: float = 300.0
_RATE_MAX_BUCKETS: int = 10000


def _prune_rate_buckets(now: float, window_sec: int = 60) -> None:
    """Remove expired timestamps and empty buckets. Caller must hold _RATE_LOCK."""
    stale_keys: list[str] = []
    for k, dq in _RATE_BUCKETS.items():
        while dq and now - dq[0] > window_sec:
            dq.popleft()
        if not dq:
            stale_keys.append(k)
    for k in stale_keys:
        del _RATE_BUCKETS[k]


def _enforce_rate_limit(scope: str, key: str, limit: int, window_sec: int = 60) -> None:
    global _RATE_LAST_PRUNE
    now = time.monotonic()
    bucket_key = f"{scope}:{key}"
    with _RATE_LOCK:
        if now - _RATE_LAST_PRUNE >= _RATE_PRUNE_INTERVAL_SEC:
            _prune_rate_buckets(now, window_sec=window_sec)
            _RATE_LAST_PRUNE = now
        if bucket_key not in _RATE_BUCKETS and len(_RATE_BUCKETS) >= _RATE_MAX_BUCKETS:
            _prune_rate_buckets(now, window_sec=window_sec)
            _RATE_LAST_PRUNE = now
            while len(_RATE_BUCKETS) >= _RATE_MAX_BUCKETS:
                oldest_key = next(iter(_RATE_BUCKETS))
                del _RATE_BUCKETS[oldest_key]
        dq = _RATE_BUCKETS[bucket_key]
        while dq and now - dq[0] > window_sec:
            dq.popleft()
        if len(dq) >= limit:
            raise HTTPException(status_code=429, detail="Too many requests, please retry later")
        dq.append(now)


def _extract_forwarded_ip(xff: str, trusted_ips: set[str]) -> str:
    """Pick the rightmost IP in X-Forwarded-For that is not a trusted proxy."""
    parts = [p.strip() for p in xff.split(",") if p.strip()]
    for candidate in reversed(parts):
        if candidate not in trusted_ips:
            return candidate
    return ""


def get_client_ip(request: Request) -> str:
    peer = request.client.host if request.client else "unknown"
    trusted_ips = get_trusted_proxy_ips()
    if trust_proxy_headers() and peer in trusted_ips:
        if trust_cf_connecting_ip():
            cf_ip = (request.headers.get("cf-connecting-ip") or "").strip()
            if cf_ip:
                return cf_ip
        xff = request.headers.get("x-forwarded-for") or ""
        if xff:
            picked = _extract_forwarded_ip(xff, trusted_ips)
            if picked:
                return picked
        real_ip = (request.headers.get("x-real-ip") or "").strip()
        if real_ip:
            return real_ip
    return peer


def require_admin(request: Request, x_admin_token: str | None = Header(default=None)) -> str:
    client_ip = get_client_ip(request)
    _enforce_rate_limit("admin", client_ip, limit=180, window_sec=60)
    expected = get_admin_token()
    if not x_admin_token or not hmac.compare_digest(x_admin_token.strip(), expected):
        raise HTTPException(status_code=401, detail="Invalid or missing X-Admin-Token")
    return x_admin_token


@app.get("/", include_in_schema=False)
def admin_ui():
    return FileResponse(STATIC_DIR / "admin.html")


@app.get("/health")
def health_check():
    return {"status": "ok"}


@app.get("/api/v1/public-key")
def get_public_key():
    _, pub_b64 = crypto.ensure_keypair()
    return {"algorithm": "Ed25519", "public_key_b64": pub_b64}


@app.post("/api/v1/verify")
def verify_license(body: VerifyRequest, request: Request):
    client_ip = get_client_ip(request)
    _enforce_rate_limit("verify", client_ip, limit=60, window_sec=60)
    ok, status_code, message, record = db.verify_and_bind_key(
        license_key=body.key,
        device_id=body.device_id,
        client_ip=client_ip,
    )
    if not ok or record is None:
        return JSONResponse(status_code=status_code, content={"status": "denied", "error": message})

    signed_payload = {
        "status": "ok",
        "key": record["license_key"],
        "device_id": body.device_id.strip(),
        "expires_at": record["expires_at"],
        "issued_at": int(time.time()),
        "nonce": body.nonce.strip(),
    }
    payload_raw, signature_b64 = crypto.sign_payload(signed_payload)
    return {
        "status": "ok",
        "payload_raw": payload_raw,
        "signature": signature_b64,
        "payload": signed_payload,
    }


@app.get("/api/admin/keys", dependencies=[Depends(require_admin)])
def admin_list_keys(
    search: str = "",
    limit: int = Query(default=200, ge=1, le=1000),
    offset: int = Query(default=0, ge=0),
):
    return {"keys": db.list_keys(search=search, limit=limit, offset=offset)}


@app.post("/api/admin/keys", dependencies=[Depends(require_admin)])
def admin_create_keys(body: CreateKeysRequest):
    keys = db.create_keys(
        count=body.count,
        prefix=body.prefix,
        duration_hours=body.duration_hours,
        max_devices=body.max_devices,
        note=body.note,
        activate_on_first_use=body.activate_on_first_use,
        initial_device_id=body.initial_device_id,
    )
    return {"created": keys}


@app.post("/api/admin/keys/{license_key}/ban", dependencies=[Depends(require_admin)])
def admin_ban_key(license_key: str, body: BanRequest):
    if not db.set_ban_status(license_key, True, body.reason):
        raise HTTPException(status_code=404, detail="Key not found")
    return {"ok": True}


@app.post("/api/admin/keys/{license_key}/unban", dependencies=[Depends(require_admin)])
def admin_unban_key(license_key: str):
    if not db.set_ban_status(license_key, False, ""):
        raise HTTPException(status_code=404, detail="Key not found")
    return {"ok": True}


@app.post("/api/admin/keys/{license_key}/reset-device", dependencies=[Depends(require_admin)])
def admin_reset_device(license_key: str):
    if not db.reset_devices(license_key):
        raise HTTPException(status_code=404, detail="Key not found")
    return {"ok": True}


@app.post("/api/admin/keys/{license_key}/extend", dependencies=[Depends(require_admin)])
def admin_extend_key(license_key: str, body: ExtendRequest):
    if not db.extend_key(license_key, body.extra_hours):
        raise HTTPException(status_code=404, detail="Key not found")
    return {"ok": True}


@app.delete("/api/admin/keys/{license_key}", dependencies=[Depends(require_admin)])
def admin_delete_key(license_key: str):
    if not db.delete_key(license_key):
        raise HTTPException(status_code=404, detail="Key not found")
    return {"ok": True}


@app.get("/api/admin/logs", dependencies=[Depends(require_admin)])
def admin_list_logs(limit: int = Query(default=50, ge=1, le=500)):
    return {"logs": db.list_logs(limit)}


def _getkey_internal_url() -> str:
    raw = os.environ.get("GETKEY_INTERNAL_URL") or os.environ.get("GETKEY_UPSTREAM_URL") or "http://127.0.0.1:8010"
    return raw.strip().rstrip("/")


def _rewrite_upstream_location(location: str, upstream_base: str) -> str:
    if not location:
        return location
    if location == upstream_base:
        return "/"
    if location.startswith((f"{upstream_base}/", f"{upstream_base}?", f"{upstream_base}#")):
        suffix = location[len(upstream_base) :]
        return suffix if suffix.startswith("/") else f"/{suffix}"
    parsed_loc = urlparse(location)
    parsed_base = urlparse(upstream_base)
    if (
        parsed_loc.scheme
        and parsed_loc.scheme == parsed_base.scheme
        and parsed_loc.netloc
        and parsed_loc.netloc == parsed_base.netloc
    ):
        rewritten = parsed_loc.path or "/"
        if parsed_loc.query:
            rewritten = f"{rewritten}?{parsed_loc.query}"
        if parsed_loc.fragment:
            rewritten = f"{rewritten}#{parsed_loc.fragment}"
        return rewritten
    return location


def _get_getkey_client(fastapi_app: FastAPI):
    cached = getattr(fastapi_app.state, "getkey_client", None)
    cached_cls = getattr(fastapi_app.state, "getkey_client_cls", None)
    if cached is None or cached_cls is not httpx.AsyncClient:
        cached = httpx.AsyncClient(timeout=20.0, follow_redirects=False)
        fastapi_app.state.getkey_client = cached
        fastapi_app.state.getkey_client_cls = httpx.AsyncClient
    return cached


async def _proxy_to_getkey(request: Request, upstream_path: str | None = None) -> Response:
    """Forward GetKey portal routes landing on :443 (e.g. when a shortener strips :8443) to local GetKey."""
    base = _getkey_internal_url()
    if not base:
        raise HTTPException(status_code=404, detail="Not Found")

    path = upstream_path if upstream_path is not None else request.url.path
    target_url = f"{base}{path}"
    if request.url.query:
        target_url = f"{target_url}?{request.url.query}"

    peer = request.client.host if request.client else ""
    trusted_ips = get_trusted_proxy_ips()
    from_trusted = trust_proxy_headers() and peer in trusted_ips

    fwd_headers: dict[str, str] = {}
    for key in ("user-agent", "accept", "content-type", "cookie"):
        val = request.headers.get(key)
        if val:
            fwd_headers[key] = val

    if path == "/api/admin/overview":
        admin_tok = request.headers.get("x-admin-token")
        if admin_tok:
            fwd_headers["x-admin-token"] = admin_tok

    # Strip untrusted client CF-Connecting-IP; only forward when explicitly trusted.
    if from_trusted and trust_cf_connecting_ip():
        cf_ip = (request.headers.get("cf-connecting-ip") or "").strip()
        if cf_ip:
            fwd_headers["cf-connecting-ip"] = cf_ip

    real_ip = get_client_ip(request)
    if real_ip and real_ip != "unknown":
        fwd_headers["x-real-ip"] = real_ip

    if from_trusted and request.headers.get("x-forwarded-for"):
        existing_xff = request.headers["x-forwarded-for"].strip()
        fwd_headers["x-forwarded-for"] = f"{existing_xff}, {peer}" if peer else existing_xff
    elif real_ip and real_ip != "unknown":
        fwd_headers["x-forwarded-for"] = real_ip

    fwd_host = (request.headers.get("x-forwarded-host") if from_trusted else None) or request.headers.get("host")
    if fwd_host:
        fwd_headers["x-forwarded-host"] = fwd_host

    fwd_proto = (request.headers.get("x-forwarded-proto") if from_trusted else None) or request.url.scheme
    if fwd_proto:
        fwd_headers["x-forwarded-proto"] = fwd_proto

    body = await request.body()
    client = _get_getkey_client(request.app)
    try:
        upstream = await client.request(
            method=request.method,
            url=target_url,
            headers=fwd_headers,
            content=body if body else None,
        )
    except httpx.HTTPError as exc:
        raise HTTPException(status_code=502, detail=f"GetKey upstream unreachable: {type(exc).__name__}")

    resp_headers: dict[str, str] = {}
    if "location" in upstream.headers:
        resp_headers["location"] = _rewrite_upstream_location(upstream.headers["location"], base)
    resp = Response(
        content=upstream.content,
        status_code=upstream.status_code,
        headers=resp_headers,
        media_type=upstream.headers.get("content-type"),
    )
    if hasattr(upstream.headers, "get_list"):
        for cookie_hdr in upstream.headers.get_list("set-cookie"):
            resp.headers.append("set-cookie", cookie_hdr)
    elif "set-cookie" in upstream.headers:
        resp.headers.append("set-cookie", upstream.headers["set-cookie"])
    return resp


@app.api_route("/get-key", methods=["GET"], include_in_schema=False)
@app.api_route("/get-key/", methods=["GET"], include_in_schema=False)
@app.api_route("/step", methods=["GET"], include_in_schema=False)
@app.api_route("/step2", methods=["GET"], include_in_schema=False)
@app.api_route("/unlock", methods=["GET"], include_in_schema=False)
@app.api_route("/admin", methods=["GET"], include_in_schema=False)
@app.api_route("/static/{path:path}", methods=["GET"], include_in_schema=False)
@app.api_route("/api/v1/challenge", methods=["GET"], include_in_schema=False)
@app.api_route("/api/v1/sessions", methods=["POST"], include_in_schema=False)
@app.api_route("/api/v1/step/init", methods=["POST"], include_in_schema=False)
@app.api_route("/api/v1/step2/init", methods=["POST"], include_in_schema=False)
@app.api_route("/api/v1/claim", methods=["POST"], include_in_schema=False)
@app.api_route("/api/admin/overview", methods=["GET"], include_in_schema=False)
async def proxy_getkey_routes(request: Request):
    return await _proxy_to_getkey(request)


@app.api_route("/get-key/admin", methods=["GET"], include_in_schema=False)
async def proxy_getkey_admin_alias(request: Request):
    return await _proxy_to_getkey(request, upstream_path="/admin")
