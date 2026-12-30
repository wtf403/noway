"""Focused security and operations checks for the account/admin boundary."""
from __future__ import annotations

import hashlib
import json
import secrets
import time
import uuid
from dataclasses import replace

from fastapi.testclient import TestClient
from cryptography.fernet import Fernet

from app.main import create_app
from app.service import isoformat, utcnow


def test_apple_challenge_session_replay_expiry_revocation_and_account_delete(settings, monkeypatch):
    from app import auth

    revoked = []
    monkeypatch.setattr(auth, "verify_identity_token", lambda settings, identity, nonce: "apple-subject")
    monkeypatch.setattr(auth, "exchange_apple_code", lambda settings, code, subject: "refresh-token")
    monkeypatch.setattr(auth, "revoke_apple_grant", lambda settings, token: revoked.append(token))
    configured = replace(settings, apple_vault_key=Fernet.generate_key().decode(), session_seconds=60)
    with TestClient(create_app(configured)) as client:
        challenge = client.post("/v1/auth/apple/challenge")
        assert challenge.status_code == 200
        nonce = challenge.json()["nonce"]
        session = client.post("/v1/auth/apple/session", json={
            "identity": "identity-token-value-123456",
            "code": "authorization-code",
            "nonce": nonce,
        })
        assert session.status_code == 200, session.text
        token = session.json()["session"]
        assert session.json()["accountScope"] and "refresh" not in session.text
        assert client.get("/v1/auth/apple/session", headers={"Authorization": f"Bearer {token}"}).status_code == 204
        replay = client.post("/v1/auth/apple/session", json={
            "identity": "identity-token-value-123456", "code": "authorization-code", "nonce": nonce,
        })
        assert replay.status_code == 401
        expired_nonce = client.post("/v1/auth/apple/challenge").json()["nonce"]
        with client.app.state.database.transaction() as con:
            import hashlib
            con.execute("UPDATE apple_challenges SET expires_at=? WHERE nonce_hash=?",
                        ("2000-01-01T00:00:00+00:00", hashlib.sha256(expired_nonce.encode()).hexdigest()))
        expired = client.post("/v1/auth/apple/session", json={
            "identity": "identity-token-value-123456", "code": "authorization-code",
            "nonce": expired_nonce,
        })
        assert expired.status_code == 401
        removed = client.delete("/v1/auth/apple/account", headers={"Authorization": f"Bearer {token}"})
        assert removed.status_code == 204
        assert revoked == ["refresh-token"]
        assert client.get("/v1/auth/apple/session", headers={"Authorization": f"Bearer {token}"}).status_code == 401


def _session(client, account_id: str | None = None):
    account_id = account_id or str(uuid.uuid4())
    token = secrets.token_urlsafe(40)
    scope = secrets.token_hex(32)
    now = isoformat(utcnow())
    with client.app.state.database.transaction() as con:
        con.execute(
            "INSERT INTO accounts(id,apple_subject,account_scope,created_at,updated_at) VALUES(?,?,?,?,?)",
            (account_id, "apple-" + account_id, scope, now, now),
        )
        con.execute(
            "INSERT INTO sessions(token_hash,account_id,created_at,expires_at,last_seen_at) VALUES(?,?,?,?,?)",
            (hashlib.sha256(token.encode()).hexdigest(), account_id, now, "9999-12-31T00:00:00+00:00", now),
        )
    return account_id, token, scope


def _upload(client, token, client_id):
    return client.post(
        "/v1/jobs",
        headers={"Authorization": f"Bearer {token}"},
        files={"video": ("source.mp4", b"\x00\x00\x00\x18ftypmp42" + b"x" * 64, "video/mp4")},
        data={"client_id": client_id, "owner": "spoofed-owner", "format": "splat-video-v1"},
    )


def test_authenticated_account_owns_jobs_and_private_results(settings):
    with TestClient(create_app(settings)) as client:
        account_a, token_a, _ = _session(client)
        account_b, token_b, _ = _session(client)
        job = _upload(client, token_a, str(uuid.uuid4()))
        assert job.status_code == 201, job.text
        job_id = job.json()["id"]
        assert client.get(f"/v1/jobs/{job_id}", headers={"Authorization": f"Bearer {token_b}"}).status_code == 404
        assert client.get("/v1/jobs", headers={"Authorization": f"Bearer {token_b}"}).json()["jobs"] == []
        mine = client.get("/v1/jobs", headers={"Authorization": f"Bearer {token_a}"}).json()["jobs"]
        assert [row["id"] for row in mine] == [job_id]
        assert mine[0]["scene"] is None or mine[0]["scene"]["owner"] == account_a


def test_expired_and_revoked_sessions_are_denied(settings):
    with TestClient(create_app(settings)) as client:
        account, token, _ = _session(client)
        with client.app.state.database.transaction() as con:
            con.execute("UPDATE sessions SET expires_at=? WHERE account_id=?", ("2000-01-01T00:00:00+00:00", account))
        assert client.get("/v1/jobs", headers={"Authorization": f"Bearer {token}"}).status_code == 401
        account, token, _ = _session(client)
        response = client.delete("/v1/auth/apple/session", headers={"Authorization": f"Bearer {token}"})
        assert response.status_code == 204
        assert client.get("/v1/jobs", headers={"Authorization": f"Bearer {token}"}).status_code == 401


def test_job_events_replay_snapshot_and_admin_retry_is_audited(settings):
    admin = "admin-test-" + secrets.token_urlsafe(24)
    with TestClient(create_app(replace(settings, admin_token=admin))) as client:
        account, token, _ = _session(client)
        job = _upload(client, token, str(uuid.uuid4())).json()
        with client.app.state.database.transaction() as con:
            con.execute("UPDATE jobs SET status='failed',error='worker failed' WHERE id=?", (job["id"],))
        stream = client.get(f"/v1/jobs/{job['id']}/events", headers={"Authorization": f"Bearer {token}"})
        assert stream.status_code == 200 and "event: job" in stream.text and job["id"] in stream.text
        assert client.get("/admin/api/overview").status_code == 403
        login = client.post("/admin/login", data={"username": "admin", "password": admin}, follow_redirects=False)
        assert login.status_code in (302, 303)
        console = client.get("/admin/api/console")
        assert console.status_code == 200 and "Noway operations" in console.text
        overview = client.get("/admin/api/overview")
        assert overview.status_code == 200 and overview.json()["counts"]["failed"] == 1
        retried = client.post(f"/admin/api/jobs/{job['id']}/retry")
        assert retried.status_code == 200 and retried.json()["status"] == "queued"
        actions = client.get("/admin/api/audit").json()["rows"]
        assert any(row["action"] == "job.retry" and row["entity_id"] == job["id"] for row in actions)


def test_push_registration_is_account_scoped_and_revisioned(settings):
    installation = str(uuid.uuid4())
    with TestClient(create_app(settings)) as client:
        account_a, token_a, _ = _session(client)
        account_b, token_b, _ = _session(client)
        put = client.put(f"/v1/me/push-installations/{installation}", headers={"Authorization": f"Bearer {token_a}"}, json={"revision": 1, "token": "apns-secret-value"})
        assert put.status_code == 204 and put.headers["x-noway-push-enabled"] == "1"
        assert "apns-secret" not in put.text
        assert client.get(f"/v1/me/push-installations/{installation}", headers={"Authorization": f"Bearer {token_b}"}).headers["x-noway-push-enabled"] == "0"
        stale = client.put(f"/v1/me/push-installations/{installation}", headers={"Authorization": f"Bearer {token_a}"}, json={"revision": 0, "token": "other"})
        assert stale.status_code == 409
        deleted = client.request("DELETE", f"/v1/me/push-installations/{installation}", headers={"Authorization": f"Bearer {token_a}"}, json={"revision": 2})
        assert deleted.status_code == 204 and deleted.headers["x-noway-push-enabled"] == "0"
