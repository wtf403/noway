"""Apple account authentication and opaque Noway sessions.

Apple identity tokens are verified against Apple's rotating JWKS.  The API only
ever returns an opaque Noway session token.  Database rows contain hashes of
those tokens, never bearer credentials.
"""
from __future__ import annotations

import hashlib
import json
import os
import secrets
import stat
import time
import urllib.request
import uuid
from datetime import datetime, timedelta, timezone
from typing import Optional

import jwt
import httpx
from cryptography.fernet import Fernet, InvalidToken
from cryptography.hazmat.primitives import serialization
from fastapi import APIRouter, HTTPException, Request
from fastapi.responses import JSONResponse, Response
from pydantic import BaseModel, Field

from .service import isoformat, utcnow

router = APIRouter()
APPLE = "https://appleid.apple.com"
NONCE_TTL = 5 * 60


def sha256(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _token_hash(token: str) -> str:
    return sha256(token)


def verify_identity_token(settings, identity: str, nonce: Optional[str]) -> str:
    """Return Apple's stable subject after signature, issuer, audience and nonce checks."""
    if not identity or len(identity) > 32_000:
        raise ValueError("identity token is missing or oversized")
    try:
        header = jwt.get_unverified_header(identity)
        key_id = header.get("kid")
        if not isinstance(key_id, str):
            raise ValueError("identity token has no key id")
        with urllib.request.urlopen(settings.apple_jwks_url, timeout=5) as response:
            document = json.load(response)
        keys = document.get("keys", []) if isinstance(document, dict) else []
        key_doc = next((key for key in keys if key.get("kid") == key_id), None)
        if key_doc is None:
            raise ValueError("Apple signing key is unavailable")
        key = jwt.algorithms.ECAlgorithm.from_jwk(json.dumps(key_doc))
        claims = jwt.decode(
            identity,
            key=key,
            algorithms=["ES256"],
            audience=settings.apple_audience,
            issuer=settings.apple_issuer,
            options={"require": ["sub", "iss", "aud", "exp", "iat"]},
        )
    except Exception as exc:
        raise ValueError("Apple identity token could not be verified") from exc
    claim_nonce = claims.get("nonce")
    if nonce is not None and claim_nonce not in (nonce, sha256(nonce)):
        raise ValueError("Apple identity nonce does not match the challenge")
    subject = claims.get("sub")
    if not isinstance(subject, str) or not subject or len(subject) > 255:
        raise ValueError("Apple identity subject is invalid")
    return subject


def _read_private_file(path, label: str) -> bytes:
    """Read a small server credential without following a symlink."""
    if not path or not path.is_absolute():
        raise RuntimeError(f"{label} is not configured")
    try:
        flags = os.O_RDONLY | os.O_NOFOLLOW
        fd = os.open(path, flags)
        try:
            metadata = os.fstat(fd)
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_size < 1 or metadata.st_size > 16384:
                raise ValueError
            chunks = []
            remaining = metadata.st_size
            while remaining:
                chunk = os.read(fd, remaining)
                if not chunk:
                    raise ValueError
                chunks.append(chunk)
                remaining -= len(chunk)
            return b"".join(chunks)
        finally:
            os.close(fd)
    except (OSError, ValueError):
        raise RuntimeError(f"{label} is not a readable credential file") from None


def _apple_client_secret(settings) -> str:
    if settings.apple_client_secret:
        return settings.apple_client_secret
    if not all(isinstance(v, str) and v for v in (settings.apple_team_id, settings.apple_key_id)):
        raise RuntimeError("Apple client credentials are not configured")
    if not settings.apple_private_key_file:
        raise RuntimeError("Apple client credentials are not configured")
    try:
        key = serialization.load_pem_private_key(
            _read_private_file(settings.apple_private_key_file, "Apple signing key"), password=None
        )
        if not hasattr(key, "curve") or key.curve.name != "secp256r1":
            raise ValueError
    except (TypeError, ValueError):
        raise RuntimeError("Apple signing key is invalid") from None
    now = int(time.time())
    return jwt.encode(
        {"iss": settings.apple_team_id, "iat": now, "exp": now + 600,
         "aud": settings.apple_issuer, "sub": settings.apple_client_id},
        key, algorithm="ES256", headers={"kid": settings.apple_key_id},
    )


def _apple_vault(settings) -> Fernet:
    raw = settings.apple_vault_key
    if not raw and settings.apple_vault_key_file:
        raw = _read_private_file(settings.apple_vault_key_file, "Apple grant vault key").decode("ascii").strip()
    if not raw:
        raise RuntimeError("Apple grant vault is not configured")
    try:
        return Fernet(raw.encode("ascii"))
    except (ValueError, UnicodeEncodeError):
        raise RuntimeError("Apple grant vault key is invalid") from None


def _apple_post(settings, endpoint: str, data: dict) -> dict:
    try:
        response = httpx.post(
            f"{APPLE}/auth/{endpoint}",
            data={**data, "client_id": settings.apple_client_id,
                  "client_secret": _apple_client_secret(settings)},
            timeout=8,
            follow_redirects=False,
        )
    except (httpx.RequestError, RuntimeError):
        raise HTTPException(status_code=503, detail="Apple identity service unavailable") from None
    if response.status_code != 200:
        # Apple may return credentials in an error body. Never forward it.
        raise HTTPException(status_code=503 if response.status_code >= 500 or response.status_code == 429 else 401,
                            detail="Apple did not complete the request")
    try:
        value = response.json()
    except ValueError:
        raise HTTPException(status_code=503, detail="Apple identity service unavailable") from None
    if not isinstance(value, dict):
        raise HTTPException(status_code=503, detail="Apple identity service unavailable")
    return value


def exchange_apple_code(settings, code: str, subject: str) -> str:
    result = _apple_post(settings, "token", {"code": code, "grant_type": "authorization_code"})
    refresh = result.get("refresh_token")
    identity = result.get("id_token")
    if not isinstance(refresh, str) or not refresh or not isinstance(identity, str) or not identity:
        raise HTTPException(status_code=401, detail="Apple authorization did not complete")
    try:
        exchanged_subject = verify_identity_token(settings, identity, None)
    except ValueError:
        raise HTTPException(status_code=401, detail="Apple authorization did not match the identity") from None
    if exchanged_subject != subject:
        raise HTTPException(status_code=401, detail="Apple authorization did not match the identity")
    return refresh


def revoke_apple_grant(settings, refresh_token: str) -> None:
    _apple_post(settings, "revoke", {"token": refresh_token, "token_type_hint": "refresh_token"})


def session_principal(request: Request) -> Optional[str]:
    """Return the authenticated account id, or None for a guest request."""
    authorization = request.headers.get("authorization", "")
    if not authorization.startswith("Bearer "):
        return None
    token = authorization[7:].strip()
    if not token or len(token) > 512:
        return None
    database = getattr(request.app.state, "database", None)
    if database is None:
        return None
    now = isoformat(_now())
    with database.read() as connection:
        row = connection.execute(
            """SELECT s.account_id, s.expires_at, a.deleted_at
               FROM sessions s JOIN accounts a ON a.id=s.account_id
               WHERE s.token_hash=? AND s.revoked_at IS NULL""",
            (_token_hash(token),),
        ).fetchone()
    if row is None or row["deleted_at"] or row["expires_at"] <= now:
        return None
    return str(row["account_id"])


def require_account(request: Request) -> str:
    account_id = getattr(request.state, "principal", None)
    if not isinstance(account_id, str) or not account_id:
        raise HTTPException(status_code=401, detail="Authentication required")
    return account_id


class SessionRequest(BaseModel):
    identity: str = Field(min_length=20, max_length=32_000)
    code: str = Field(min_length=1, max_length=32_000)
    nonce: str = Field(min_length=30, max_length=256)


@router.post("/v1/auth/apple/challenge")
def challenge(request: Request):
    nonce = secrets.token_urlsafe(32)
    now = _now()
    with request.app.state.database.transaction() as connection:
        connection.execute("DELETE FROM apple_challenges WHERE expires_at < ?", (isoformat(now),))
        if connection.execute("SELECT COUNT(*) FROM apple_challenges WHERE consumed_at IS NULL").fetchone()[0] >= 10000:
            raise HTTPException(status_code=429, detail="Too many pending sign-in requests")
        connection.execute(
            "INSERT INTO apple_challenges(nonce_hash,created_at,expires_at) VALUES(?,?,?)",
            (sha256(nonce), isoformat(now), isoformat(now + timedelta(seconds=NONCE_TTL))),
        )
    return {"nonce": nonce, "expiresAt": isoformat(now + timedelta(seconds=NONCE_TTL))}


@router.post("/v1/auth/apple/session")
def create_session(request: Request, body: SessionRequest):
    now = _now()
    with request.app.state.database.transaction() as connection:
        challenge_row = connection.execute(
            "SELECT * FROM apple_challenges WHERE nonce_hash=? AND consumed_at IS NULL",
            (sha256(body.nonce),),
        ).fetchone()
        if challenge_row is None or challenge_row["expires_at"] <= isoformat(now):
            raise HTTPException(status_code=401, detail="Apple sign-in challenge expired or already used")
        connection.execute(
            "UPDATE apple_challenges SET consumed_at=? WHERE nonce_hash=? AND consumed_at IS NULL",
            (isoformat(now), sha256(body.nonce)),
        )
    try:
        subject = verify_identity_token(request.app.state.settings, body.identity, body.nonce)
    except ValueError as exc:
        raise HTTPException(status_code=401, detail=str(exc)) from exc
    refresh = exchange_apple_code(request.app.state.settings, body.code, subject)
    try:
        vault = _apple_vault(request.app.state.settings)
        encrypted_refresh = vault.encrypt(refresh.encode("utf-8"))
    except RuntimeError as exc:
        raise HTTPException(status_code=503, detail="Apple account storage is not configured") from exc
    now = _now()
    with request.app.state.database.transaction() as connection:
        account = connection.execute(
            "SELECT * FROM accounts WHERE apple_subject=? AND deleted_at IS NULL", (subject,)
        ).fetchone()
        if account is None:
            account_id = str(uuid.uuid4())
            scope = secrets.token_hex(32)
            connection.execute(
                "INSERT INTO accounts(id,apple_subject,account_scope,created_at,updated_at) VALUES(?,?,?,?,?)",
                (account_id, subject, scope, isoformat(now), isoformat(now)),
            )
        else:
            account_id, scope = account["id"], account["account_scope"]
            connection.execute("UPDATE accounts SET updated_at=? WHERE id=?", (isoformat(now), account_id))
        raw = secrets.token_urlsafe(48)
        expires = now + timedelta(seconds=request.app.state.settings.session_seconds)
        connection.execute(
            "INSERT INTO sessions(token_hash,account_id,created_at,expires_at,last_seen_at) VALUES(?,?,?,?,?)",
            (_token_hash(raw), account_id, isoformat(now), isoformat(expires), isoformat(now)),
        )
        connection.execute(
            "INSERT OR IGNORE INTO apple_grants(id,account_id,encrypted_refresh_token,created_at) VALUES(?,?,?,?)",
            (str(uuid.uuid4()), account_id, encrypted_refresh, isoformat(now)),
        )
        connection.execute(
            "INSERT INTO audit_events(id,actor_account_id,action,entity_type,entity_id,metadata,created_at) VALUES(?,?,?,?,?,?,?)",
            (str(uuid.uuid4()), account_id, "session.created", "account", account_id, "{}", isoformat(now)),
        )
    return {"session": raw, "accountScope": scope, "expiresAt": isoformat(expires)}


@router.get("/v1/auth/apple/session", status_code=204)
def validate_session(request: Request):
    account_id = require_account(request)
    with request.app.state.database.transaction() as connection:
        row = connection.execute("SELECT account_scope FROM accounts WHERE id=? AND deleted_at IS NULL", (account_id,)).fetchone()
        if row is None:
            raise HTTPException(status_code=401, detail="Session is invalid")
        token = request.headers.get("authorization", "")[7:].strip()
        connection.execute("UPDATE sessions SET last_seen_at=? WHERE token_hash=?", (isoformat(_now()), _token_hash(token)))
    response = Response(status_code=204)
    response.headers["X-Noway-Account-Scope"] = row["account_scope"]
    return response


@router.delete("/v1/auth/apple/session", status_code=204)
def revoke_session(request: Request):
    account_id = require_account(request)
    token = request.headers.get("authorization", "")[7:].strip()
    with request.app.state.database.transaction() as connection:
        connection.execute("UPDATE sessions SET revoked_at=? WHERE token_hash=? AND account_id=?", (isoformat(_now()), _token_hash(token), account_id))
        connection.execute("INSERT INTO audit_events(id,actor_account_id,action,entity_type,entity_id,metadata,created_at) VALUES(?,?,?,?,?,?,?)", (str(uuid.uuid4()), account_id, "session.revoked", "account", account_id, "{}", isoformat(_now())))
    return Response(status_code=204)


@router.delete("/v1/auth/apple/account", status_code=204)
def delete_account(request: Request):
    account_id = require_account(request)
    now = isoformat(_now())
    upload_paths = []
    result_dirs = []
    with request.app.state.database.read() as connection:
        exists = connection.execute("SELECT 1 FROM accounts WHERE id=? AND deleted_at IS NULL", (account_id,)).fetchone()
        if exists is None:
            raise HTTPException(status_code=401, detail="Session is invalid")
        grants = connection.execute("SELECT id,encrypted_refresh_token FROM apple_grants WHERE account_id=?", (account_id,)).fetchall()
    try:
        vault = _apple_vault(request.app.state.settings)
        for grant in grants:
            try:
                refresh = vault.decrypt(grant["encrypted_refresh_token"]).decode("utf-8")
            except (InvalidToken, UnicodeDecodeError):
                raise HTTPException(status_code=503, detail="Apple account storage is unavailable") from None
            revoke_apple_grant(request.app.state.settings, refresh)
    except RuntimeError:
        raise HTTPException(status_code=503, detail="Apple account storage is not configured") from None
    with request.app.state.database.transaction() as connection:
        exists = connection.execute("SELECT 1 FROM accounts WHERE id=? AND deleted_at IS NULL", (account_id,)).fetchone()
        if exists is None:
            raise HTTPException(status_code=401, detail="Session is invalid")
        connection.execute("UPDATE accounts SET deleted_at=?,updated_at=? WHERE id=?", (now, now, account_id))
        connection.execute("UPDATE sessions SET revoked_at=? WHERE account_id=?", (now, account_id))
        connection.execute("DELETE FROM push_installations WHERE account_id=?", (account_id,))
        connection.execute("INSERT INTO audit_events(id,actor_account_id,action,entity_type,entity_id,metadata,created_at) VALUES(?,?,?,?,?,?,?)", (str(uuid.uuid4()), account_id, "account.deleted", "account", account_id, "{}", now))
        # Permanently remove owned uploads/results through the same database rules.
        rows = connection.execute("SELECT id FROM jobs WHERE account_id=?", (account_id,)).fetchall()
        for row in rows:
            upload = connection.execute("SELECT path FROM uploads WHERE job_id=?", (row["id"],)).fetchone()
            if upload:
                upload_paths.append(upload["path"])
            result_dirs.append(request.app.state.settings.result_dir / row["id"])
            connection.execute("DELETE FROM jobs WHERE id=?", (row["id"],))
        connection.execute("DELETE FROM apple_grants WHERE account_id=?", (account_id,))
    from pathlib import Path
    import shutil
    for path in upload_paths:
        Path(path).unlink(missing_ok=True)
    for directory in result_dirs:
        shutil.rmtree(directory, ignore_errors=True)
    return Response(status_code=204)


def install_auth_middleware(app):
    @app.middleware("http")
    async def authenticate_request(request: Request, call_next):
        request.state.principal = session_principal(request)
        authorization = request.headers.get("authorization", "")
        request.state.auth_failed = bool(authorization.startswith("Bearer ")) and request.state.principal is None
        public = request.url.path in {"/health", "/ready", "/v1/meta", "/v1/auth/apple/challenge"}
        public = public or (request.url.path == "/v1/auth/apple/session" and request.method == "POST")
        public = public or request.url.path.startswith("/v1/worker/")
        if request.state.auth_failed and not public:
            return JSONResponse({"error": "Authentication required", "status": 401}, status_code=401)
        return await call_next(request)
