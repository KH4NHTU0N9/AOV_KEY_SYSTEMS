# backend/tests/test_api.py
import os
import sys
import time
from collections import deque
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

BACKEND_DIR = Path(__file__).resolve().parent.parent
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import app as app_module  # noqa: E402
import crypto  # noqa: E402
import db  # noqa: E402


@pytest.fixture()
def client(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("KEY_AUTH_DATA_DIR", str(tmp_path))
    monkeypatch.setenv("KEY_AUTH_ADMIN_TOKEN", "test-secret-token")
    app_module._RATE_BUCKETS.clear()
    app_module._RATE_LAST_PRUNE = 0.0
    try:
        with TestClient(app_module.app) as c:
            yield c
    finally:
        app_module._RATE_BUCKETS.clear()
        app_module._RATE_LAST_PRUNE = 0.0


def test_full_license_lifecycle(client: TestClient):
    headers = {"X-Admin-Token": "test-secret-token"}

    # 1. Create a 24-hour key bound to 1 device on first use
    res = client.post(
        "/api/admin/keys",
        headers=headers,
        json={"count": 1, "prefix": "KTAOV", "duration_hours": 24, "max_devices": 1, "note": "unit-test"},
    )
    assert res.status_code == 200
    created = res.json()["created"]
    assert len(created) == 1
    key = created[0]["license_key"]
    assert key.startswith("KTAOV-")
    assert created[0]["computed_status"] == "unused"

    # 2. Fetch public key
    pub_b64 = client.get("/api/v1/public-key").json()["public_key_b64"]

    # 3. Verify on Device A (succeeds + activates + binds + valid Ed25519 signature)
    v1 = client.post(
        "/api/v1/verify",
        json={"key": key, "device_id": "DEVICE-AAA-111", "nonce": "nonce-001"},
    )
    assert v1.status_code == 200
    body = v1.json()
    assert body["status"] == "ok"
    assert crypto.verify_signature(body["payload_raw"], body["signature"], pub_b64) is True
    assert body["payload"]["nonce"] == "nonce-001"
    assert body["payload"]["device_id"] == "DEVICE-AAA-111"
    assert body["payload"]["expires_at"] > int(time.time())

    # 4. Same Device A verifies again -> succeeds
    v_repeat = client.post(
        "/api/v1/verify",
        json={"key": key, "device_id": "DEVICE-AAA-111", "nonce": "nonce-002"},
    )
    assert v_repeat.status_code == 200

    # 5. Different Device B tries same key -> rejected (device limit 1)
    v2 = client.post(
        "/api/v1/verify",
        json={"key": key, "device_id": "DEVICE-BBB-222", "nonce": "nonce-003"},
    )
    assert v2.status_code == 403
    assert "already bound" in v2.json()["error"].lower()

    # 6. Admin resets device binding -> Device B can now activate
    reset_res = client.post(f"/api/admin/keys/{key}/reset-device", headers=headers)
    assert reset_res.status_code == 200
    v3 = client.post(
        "/api/v1/verify",
        json={"key": key, "device_id": "DEVICE-BBB-222", "nonce": "nonce-004"},
    )
    assert v3.status_code == 200

    # 7. Admin bans key -> verification fails
    ban_res = client.post(f"/api/admin/keys/{key}/ban", headers=headers, json={"reason": "Chargeback"})
    assert ban_res.status_code == 200
    v4 = client.post(
        "/api/v1/verify",
        json={"key": key, "device_id": "DEVICE-BBB-222", "nonce": "nonce-005"},
    )
    assert v4.status_code == 403
    assert "Chargeback" in v4.json()["error"]


def test_expired_key_and_admin_auth(client: TestClient):
    # Admin endpoint without token must return 401
    unauth = client.get("/api/admin/keys")
    assert unauth.status_code == 401

    headers = {"X-Admin-Token": "test-secret-token"}
    res = client.post(
        "/api/admin/keys",
        headers=headers,
        json={"count": 1, "duration_hours": 1, "activate_on_first_use": False},
    )
    key = res.json()["created"][0]["license_key"]

    # Force expiry in DB to the past
    with db.get_conn() as conn:
        conn.execute("UPDATE licenses SET expires_at = ? WHERE license_key = ?", (int(time.time()) - 10, key))

    v = client.post("/api/v1/verify", json={"key": key, "device_id": "DEV-999", "nonce": "n-exp"})
    assert v.status_code == 403
    assert "expired" in v.json()["error"].lower()


def test_initial_device_id_and_admin_xss_escaping(client: TestClient):
    headers = {"X-Admin-Token": "test-secret-token"}
    res = client.post(
        "/api/admin/keys",
        headers=headers,
        json={
            "count": 1,
            "duration_hours": 24,
            "max_devices": 1,
            "note": "<img src=x onerror=alert(1)>",
            "initial_device_id": "BOUND-DEV-001",
        },
    )
    assert res.status_code == 200
    created = res.json()["created"][0]
    assert created["bound_devices"] == ["BOUND-DEV-001"]

    bad_dev = client.post(
        "/api/v1/verify",
        json={"key": created["license_key"], "device_id": "OTHER-DEV-002", "nonce": "n-bound"},
    )
    assert bad_dev.status_code == 403

    good_dev = client.post(
        "/api/v1/verify",
        json={"key": created["license_key"], "device_id": "BOUND-DEV-001", "nonce": "n-bound2"},
    )
    assert good_dev.status_code == 200

    admin_html = (BACKEND_DIR / "static" / "admin.html").read_text(encoding="utf-8")
    assert "function escHtml" in admin_html
    assert "data-act=" in admin_html
    assert "onclick=\"copyText" not in admin_html


def test_health_endpoint(client: TestClient):
    res = client.get("/health")
    assert res.status_code == 200
    assert res.json() == {"status": "ok"}


def test_proxy_headers_and_per_client_rate_limiting(client: TestClient, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("TRUST_PROXY_HEADERS", "true")
    admin_headers = {"X-Admin-Token": "test-secret-token"}
    res = client.post(
        "/api/admin/keys",
        headers=admin_headers,
        json={"count": 1, "duration_hours": 24, "max_devices": 1},
    )
    assert res.status_code == 200
    key = res.json()["created"][0]["license_key"]

    # 60 verify requests from 203.0.113.10 succeed; 61st is rate-limited (429)
    for idx in range(60):
        v = client.post(
            "/api/v1/verify",
            headers={"CF-Connecting-IP": "203.0.113.10"},
            json={"key": key, "device_id": "DEV-PROXY-01", "nonce": f"nonce-{idx:03d}"},
        )
        assert v.status_code == 200

    blocked = client.post(
        "/api/v1/verify",
        headers={"CF-Connecting-IP": "203.0.113.10"},
        json={"key": key, "device_id": "DEV-PROXY-01", "nonce": "nonce-061"},
    )
    assert blocked.status_code == 429

    # Another client IP is unaffected
    other = client.post(
        "/api/v1/verify",
        headers={"CF-Connecting-IP": "203.0.113.11"},
        json={"key": key, "device_id": "DEV-PROXY-01", "nonce": "nonce-other"},
    )
    assert other.status_code == 200

    # CF-Connecting-IP takes precedence over X-Forwarded-For
    precedence = client.post(
        "/api/v1/verify",
        headers={"CF-Connecting-IP": "203.0.113.20", "X-Forwarded-For": "198.51.100.7, 10.0.0.1"},
        json={"key": key, "device_id": "DEV-PROXY-01", "nonce": "nonce-prec"},
    )
    assert precedence.status_code == 200

    # Fallback to first comma-separated X-Forwarded-For IP
    xff = client.post(
        "/api/v1/verify",
        headers={"X-Forwarded-For": "198.51.100.7, 10.0.0.1"},
        json={"key": key, "device_id": "DEV-PROXY-01", "nonce": "nonce-xff"},
    )
    assert xff.status_code == 200

    logs = client.get("/api/admin/logs?limit=10", headers=admin_headers).json()["logs"]
    logged_ips = [entry["client_ip"] for entry in logs]
    assert logged_ips[0] == "198.51.100.7"
    assert logged_ips[1] == "203.0.113.20"
    assert logged_ips[2] == "203.0.113.11"


def test_proxy_headers_ignored_when_untrusted(client: TestClient, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setenv("TRUST_PROXY_HEADERS", "false")
    admin_headers = {"X-Admin-Token": "test-secret-token"}
    res = client.post(
        "/api/admin/keys",
        headers=admin_headers,
        json={"count": 1, "duration_hours": 24, "max_devices": 1},
    )
    assert res.status_code == 200
    key = res.json()["created"][0]["license_key"]

    # Spoofed CF-Connecting-IP / X-Forwarded-For headers must collapse onto request.client.host ("testclient")
    for idx in range(60):
        v = client.post(
            "/api/v1/verify",
            headers={"CF-Connecting-IP": f"198.51.100.{idx + 1}", "X-Forwarded-For": f"192.0.2.{idx + 1}"},
            json={"key": key, "device_id": "DEV-SPOOF-01", "nonce": f"nonce-s-{idx:03d}"},
        )
        assert v.status_code == 200

    blocked = client.post(
        "/api/v1/verify",
        headers={"CF-Connecting-IP": "203.0.113.99", "X-Forwarded-For": "203.0.113.99"},
        json={"key": key, "device_id": "DEV-SPOOF-01", "nonce": "nonce-s-061"},
    )
    assert blocked.status_code == 429

    logs = client.get("/api/admin/logs?limit=5", headers=admin_headers).json()["logs"]
    assert all(entry["client_ip"] == "testclient" for entry in logs)


def test_rate_bucket_pruning(client: TestClient):
    app_module._RATE_BUCKETS["verify:192.0.2.99"] = deque([time.monotonic() - 120.0])
    app_module._RATE_LAST_PRUNE = time.monotonic() - 600.0

    app_module._enforce_rate_limit("verify", "192.0.2.100", limit=60, window_sec=60)

    assert "verify:192.0.2.99" not in app_module._RATE_BUCKETS
    assert "verify:192.0.2.100" in app_module._RATE_BUCKETS


def test_admin_logs_limit_bounds(client: TestClient):
    headers = {"X-Admin-Token": "test-secret-token"}
    assert client.get("/api/admin/logs?limit=0", headers=headers).status_code == 422
    assert client.get("/api/admin/logs?limit=501", headers=headers).status_code == 422
    assert client.get("/api/admin/logs?limit=1", headers=headers).status_code == 200
    assert client.get("/api/admin/logs?limit=500", headers=headers).status_code == 200


def test_getkey_proxy_routes_and_fallback(client: TestClient, monkeypatch: pytest.MonkeyPatch):
    import httpx

    captured: list[tuple[str, str, dict, bytes | None]] = []

    class FakeResponse:
        def __init__(self, status_code: int, content: bytes, content_type: str):
            self.status_code = status_code
            self.content = content
            self.headers = {"content-type": content_type}

    class FakeAsyncClient:
        def __init__(self, **_kwargs):
            pass

        async def __aenter__(self):
            return self

        async def __aexit__(self, *_args):
            return False

        async def request(self, method: str, url: str, headers: dict, content: bytes | None):
            captured.append((method, url, headers, content))
            if "/api/v1/step/init" in url:
                return FakeResponse(200, b'{"ok":true,"step":3}', "application/json")
            return FakeResponse(200, b"<html>step3</html>", "text/html; charset=utf-8")

    monkeypatch.setenv("GETKEY_INTERNAL_URL", "http://127.0.0.1:8010")
    monkeypatch.setattr(httpx, "AsyncClient", FakeAsyncClient)

    r_get = client.get("/step?step=3&token=tok123", headers={"User-Agent": "Mozilla/5.0"})
    assert r_get.status_code == 200
    assert r_get.text == "<html>step3</html>"
    assert captured[-1][0] == "GET"
    assert captured[-1][1] == "http://127.0.0.1:8010/step?step=3&token=tok123"

    r_post = client.post("/api/v1/step/init?step=3&token=tok123", json={"probe": 1})
    assert r_post.status_code == 200
    assert r_post.json() == {"ok": True, "step": 3}
    assert captured[-1][0] == "POST"
    assert captured[-1][1] == "http://127.0.0.1:8010/api/v1/step/init?step=3&token=tok123"

    class DownAsyncClient(FakeAsyncClient):
        async def request(self, method: str, url: str, headers: dict, content: bytes | None):
            raise httpx.ConnectError("refused")

    monkeypatch.setattr(httpx, "AsyncClient", DownAsyncClient)
    r_down = client.get("/step?step=3&token=tok123")
    assert r_down.status_code == 502
