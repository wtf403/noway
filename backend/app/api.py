"""HTTP v1 routes."""

from __future__ import annotations

import re
from datetime import datetime, timezone
from typing import Optional

from fastapi import APIRouter, File, Form, HTTPException, Request, UploadFile
from pydantic import BaseModel, Field
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response, StreamingResponse
import asyncio
import json

from .config import MP4_FORMAT, MP4_PASSTHROUGH
from .contract import (
    availability_payload,
    contract_of,
    feed_payload,
    job_payload,
    jobs_payload,
    meta_payload,
    profile_payload,
    scene_payload,
    scenes_payload,
    share_payload,
    trash_payload,
)
from .media import file_response, resolve_file
from .models import (
    Health,
    ProfileCreate,
)
from .profiles import ProfileError
from .service import PIPELINES, DEFAULT_PIPELINE, SHARE_CODE_PATTERN, JobCapacityError, ShareError, UploadError, isoformat, utcnow
from .auth import require_account
from .share_page import render_landing, render_share_page

router = APIRouter()


class PushMutation(BaseModel):
    revision: int = Field(ge=0, le=2**63 - 1)
    token: Optional[str] = Field(default=None, min_length=1, max_length=512)


@router.get("/health", response_model=Health)
def health(request: Request) -> Health:
    """Liveness probe: {"status": "ok", "mode": "mock"}."""
    return Health(mode=request.app.state.settings.processing_mode)


@router.get("/ready")
def readiness(request: Request):
    """Readiness checks the authoritative database and required storage roots."""
    database = getattr(request.app.state, "database", None)
    checks = {"database": False, "upload_dir": False, "result_dir": False}
    try:
        with database.read() as connection:
            connection.execute("SELECT 1 FROM jobs LIMIT 1").fetchone()
        checks["database"] = True
    except Exception:
        pass
    settings = request.app.state.settings
    checks["upload_dir"] = settings.upload_dir.is_dir()
    checks["result_dir"] = settings.result_dir.is_dir()
    ready = all(checks.values())
    return JSONResponse({"status": "ready" if ready else "not_ready", "checks": checks}, status_code=200 if ready else 503)


def _installation_id(value: str) -> str:
    import uuid
    try:
        return str(uuid.UUID(value))
    except ValueError as exc:
        raise HTTPException(status_code=422, detail="installation id must be a UUID") from exc


@router.get("/v1/me/push-installations/{installation_id}", status_code=204)
def push_status(request: Request, installation_id: str):
    from .auth import require_account
    account_id = require_account(request)
    installation_id = _installation_id(installation_id)
    with request.app.state.database.read() as con:
        row = con.execute("SELECT enabled FROM push_installations WHERE account_id=? AND installation_id=?", (account_id, installation_id)).fetchone()
    response = Response(status_code=204)
    response.headers["X-Noway-Push-Enabled"] = "1" if row and row["enabled"] else "0"
    return response


@router.put("/v1/me/push-installations/{installation_id}", status_code=204)
def register_push(request: Request, installation_id: str, body: PushMutation):
    from .auth import require_account, sha256
    account_id = require_account(request)
    installation_id = _installation_id(installation_id)
    if body.token is None:
        raise HTTPException(status_code=422, detail="token is required when registering a push installation")
    now = isoformat(utcnow())
    with request.app.state.database.transaction() as con:
        current = con.execute("SELECT revision FROM push_installations WHERE account_id=? AND installation_id=?", (account_id, installation_id)).fetchone()
        if current and body.revision < current["revision"]:
            raise HTTPException(status_code=409, detail="push registration revision is stale")
        con.execute("""INSERT INTO push_installations(account_id,installation_id,token_hash,revision,created_at,updated_at,enabled)
                      VALUES(?,?,?,?,?,?,1) ON CONFLICT(account_id,installation_id) DO UPDATE SET token_hash=excluded.token_hash,revision=excluded.revision,updated_at=excluded.updated_at,enabled=1""",
                    (account_id, installation_id, sha256(body.token), body.revision, now, now))
        con.execute("INSERT INTO audit_events(id,actor_account_id,action,entity_type,entity_id,metadata,created_at) VALUES(?,?,?,?,?,?,?)", (str(__import__('uuid').uuid4()), account_id, "push.registered", "push_installation", installation_id, "{}", now))
    response = Response(status_code=204)
    response.headers["X-Noway-Push-Enabled"] = "1"
    return response


@router.delete("/v1/me/push-installations/{installation_id}", status_code=204)
def unregister_push(request: Request, installation_id: str, body: PushMutation):
    from .auth import require_account
    account_id = require_account(request)
    installation_id = _installation_id(installation_id)
    now = isoformat(utcnow())
    with request.app.state.database.transaction() as con:
        current = con.execute("SELECT revision FROM push_installations WHERE account_id=? AND installation_id=?", (account_id, installation_id)).fetchone()
        if current and body.revision < current["revision"]:
            raise HTTPException(status_code=409, detail="push registration revision is stale")
        con.execute("UPDATE push_installations SET token_hash=NULL,revision=?,updated_at=?,enabled=0 WHERE account_id=? AND installation_id=?", (body.revision, now, account_id, installation_id))
        con.execute("INSERT INTO audit_events(id,actor_account_id,action,entity_type,entity_id,metadata,created_at) VALUES(?,?,?,?,?,?,?)", (str(__import__('uuid').uuid4()), account_id, "push.unregistered", "push_installation", installation_id, "{}", now))
    response = Response(status_code=204)
    response.headers["X-Noway-Push-Enabled"] = "0"
    return response


@router.get("/v1/meta")
def meta(request: Request) -> Response:
    settings = request.app.state.settings
    base = {
        "mode": settings.processing_mode,
        "mock": settings.processing_mode == "mock",
        "demo": settings.demo_seconds > 0,
        "formats": list(settings.enabled_formats),
        "pipelines": [{"id": p, "format": fmt, "research_only": p == "sharp-splat-v1", "default": DEFAULT_PIPELINE[fmt] == p} for fmt, profiles in PIPELINES.items() for p in profiles],
        "max_upload_bytes": settings.max_upload_bytes,
        "server_time": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "note": ("Uploaded clips are not converted; ready jobs return bundled sample output."
                 if settings.processing_mode == "mock"
                 else f"DEMO: uploads turn ready after {settings.demo_seconds:g}s with bundled sample output; no GPU processing."
                 if settings.demo_seconds > 0
                 else "External worker required; queued jobs never simulate completion."),
    }
    if settings.capture_pipeline == MP4_PASSTHROUGH:
        # Advertised only when the deployment explicitly opts in, so the app
        # keeps its historical default until a worker for it exists.
        base.update(capture_format=MP4_FORMAT, capture_pipeline=MP4_PASSTHROUGH,
                    capture_policy="Opt-in original MP4 passthrough. No spatial inference or automatic GPU allocation.")
    return JSONResponse(meta_payload(base, contract_of(request)))


@router.get("/v1/scenes")
def scenes(request: Request) -> Response:
    return JSONResponse(
        scenes_payload(request.app.state.service.all_scenes(), contract_of(request))
    )


@router.get("/v1/feed")
def feed(request: Request, cursor: Optional[str] = None, limit: int = 20) -> Response:
    """Recommended scenes from everyone using the app, newest first."""
    if limit < 1 or limit > 100:
        raise HTTPException(status_code=422, detail="limit must be between 1 and 100")
    try:
        scenes, next_cursor = request.app.state.service.feed(cursor, limit)
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(feed_payload(scenes, next_cursor, contract_of(request)))


@router.get("/v1/me/scenes")
def my_scenes(request: Request, owner: Optional[str] = None) -> Response:
    """Scenes uploaded by one owner (the client id the app stores)."""
    try:
        account_id = getattr(request.state, "principal", None)
        scenes = (request.app.state.service.account_scenes(account_id)
                  if account_id else request.app.state.service.owner_scenes(owner or ""))
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(scenes_payload(scenes, contract_of(request)))


@router.get("/v1/scenes/{scene_id}")
def scene(request: Request, scene_id: str) -> Response:
    account_id = getattr(request.state, "principal", None)
    if account_id:
        scene = request.app.state.service.scene_for_account(scene_id, account_id)
        if scene is None:
            scene = request.app.state.service.scene_by_id(scene_id)
            if scene is not None:
                with request.app.state.database.read() as con:
                    row = con.execute("SELECT account_id FROM jobs WHERE scene_id=?", (scene_id,)).fetchone()
                if row is not None and row["account_id"]:
                    scene = None
    else:
        with request.app.state.database.read() as con:
            row = con.execute("SELECT account_id FROM jobs WHERE scene_id=?", (scene_id,)).fetchone()
        if row is not None and row["account_id"]:
            raise HTTPException(status_code=401, detail="Authentication required")
        scene = request.app.state.service.scene_by_id(scene_id)
    if scene is None:
        raise HTTPException(status_code=404, detail="Scene not found")
    return JSONResponse(scene_payload(scene, contract_of(request)))


# -- profiles ------------------------------------------------------------
# /v1/profiles/available must stay before /v1/profiles/{tag}.


@router.get("/v1/profiles/available")
def profile_available(request: Request, tag: str) -> Response:
    """Whether a tag can still be claimed (invalid, reserved or taken)."""
    return JSONResponse(
        availability_payload(
            request.app.state.profiles.availability(tag), contract_of(request)
        )
    )


@router.post("/v1/profiles", status_code=201)
def create_profile(request: Request, profile: ProfileCreate) -> Response:
    """Claim a unique tag with a display name."""
    try:
        created = request.app.state.profiles.create(profile.tag, profile.name)
    except ProfileError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(profile_payload(created, contract_of(request)), status_code=201)


@router.get("/v1/profiles/{tag}")
def get_profile(request: Request, tag: str) -> Response:
    profile = request.app.state.profiles.get(tag)
    if profile is None:
        raise HTTPException(status_code=404, detail="Profile not found")
    return JSONResponse(profile_payload(profile, contract_of(request)))


@router.post("/v1/shares")
def create_share(
    request: Request,
    job_id: str = Form(...),
    city: Optional[str] = Form(None),
    caption: Optional[str] = Form(None),
) -> Response:
    """Publish a ready clip at a short link (https://noway.video/<code>)."""
    try:
        account_id = getattr(request.state, "principal", None)
        if account_id:
            job = request.app.state.service.get_for_account(job_id, account_id)
            if job is None:
                raise ShareError("Job not found", status=404)
        else:
            with request.app.state.database.read() as con:
                row = con.execute("SELECT account_id FROM jobs WHERE id=?", (job_id,)).fetchone()
                if row is not None and row["account_id"]:
                    raise ShareError("Authentication required", status=401)
        share = request.app.state.service.create_share(job_id, city=city, caption=caption)
    except ShareError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(share_payload(share, contract_of(request)))


@router.get("/v1/shares/{code}")
def get_share(request: Request, code: str) -> Response:
    share = request.app.state.service.share(code)
    if share is None:
        raise HTTPException(status_code=404, detail="Share not found")
    return JSONResponse(share_payload(share, contract_of(request)))


@router.delete("/v1/shares/{code}", status_code=204)
def revoke_share(request: Request, code: str) -> Response:
    if not request.app.state.service.revoke_share(code):
        raise HTTPException(status_code=404, detail="Share not found")
    return Response(status_code=204)


@router.post("/v1/jobs")
def submit_job(
    request: Request,
    video: UploadFile = File(...),
    city: Optional[str] = Form(None),
    captured_at: Optional[str] = Form(None),
    client_id: Optional[str] = Form(None),
    owner: Optional[str] = Form(None),
    format: str = Form("splat-video-v1"),
    pipeline: Optional[str] = Form(None),
) -> Response:
    if format not in request.app.state.settings.enabled_formats:
        raise HTTPException(
            status_code=422, detail=f"format must be one of {', '.join(request.app.state.settings.enabled_formats)}"
        )
    principal = access_principal(request)
    try:
        job, created = request.app.state.service.submit(
            video=video.file,
            filename=video.filename or "upload.mp4",
            content_type=video.content_type or "application/octet-stream",
            city=city,
            captured_at=captured_at,
            client_id=client_id,
            format=format,
            owner=owner,
            pipeline=pipeline,
            access_principal=principal,
            account_id=principal,
        )
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    except JobCapacityError as exc:
        raise HTTPException(status_code=429, detail=str(exc)) from exc
    finally:
        video.file.close()
    # 201 for a new job, 200 when client_id replayed an existing one.
    return JSONResponse(
        job_payload(job, contract_of(request)), status_code=201 if created else 200
    )


def access_principal(request: Request) -> Optional[str]:
    """The authenticated account of this request, if any.

    Only a value set by trusted server-side auth on ``request.state`` counts.
    Client-supplied headers or form fields are never consulted, so a caller
    cannot claim to be signed in. The local checkout has no auth middleware;
    a deployment that enables private formats installs one that sets
    ``request.state.principal`` after verifying its session.
    """
    principal = getattr(request.state, "principal", None)
    return principal if isinstance(principal, str) and principal else None


@router.get("/v1/jobs/{job_id}")
def get_job(request: Request, job_id: str) -> Response:
    account_id = getattr(request.state, "principal", None)
    if account_id:
        job = request.app.state.service.get_for_account(job_id, account_id)
    else:
        with request.app.state.database.read() as con:
            private = con.execute("SELECT account_id FROM jobs WHERE id=?", (job_id,)).fetchone()
        if private is not None and private["account_id"]:
            raise HTTPException(status_code=401, detail="Authentication required")
        job = request.app.state.service.get(job_id)
    if job is None:
        raise HTTPException(status_code=404, detail="Job not found")
    return JSONResponse(job_payload(job, contract_of(request)))


@router.post("/v1/jobs/{job_id}/cancel")
def cancel_job(request: Request, job_id: str) -> Response:
    """Stop a queued or processing job; idempotent for an already cancelled one."""
    try:
        account_id = getattr(request.state, "principal", None)
        if account_id:
            if request.app.state.service.get_for_account(job_id, account_id) is None:
                raise KeyError(job_id)
        else:
            with request.app.state.database.read() as con:
                row = con.execute("SELECT account_id FROM jobs WHERE id=?", (job_id,)).fetchone()
                if row is not None and row["account_id"]:
                    raise HTTPException(status_code=401, detail="Authentication required")
        job = request.app.state.service.cancel(job_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(job_payload(job, contract_of(request)))


@router.post("/v1/jobs/{job_id}/retry")
def retry_job(request: Request, job_id: str) -> Response:
    """Requeue this same job, with its existing upload, after a failure.

    The app's Retry resumes the clip instead of sending it again as a new
    job. Idempotent for a job that is already queued again.
    """
    try:
        account_id = getattr(request.state, "principal", None)
        if account_id:
            if request.app.state.service.get_for_account(job_id, account_id) is None:
                raise KeyError(job_id)
        else:
            with request.app.state.database.read() as con:
                row = con.execute("SELECT account_id FROM jobs WHERE id=?", (job_id,)).fetchone()
                if row is not None and row["account_id"]:
                    raise HTTPException(status_code=401, detail="Authentication required")
        job = request.app.state.service.retry(job_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(job_payload(job, contract_of(request)))


@router.get("/v1/jobs")
def list_jobs(
    request: Request,
    owner: Optional[str] = None,
    status: Optional[str] = None,
) -> Response:
    """Jobs uploaded by one owner, so the app can show what is really
    preparing instead of guessing from its local cache. `status` is a
    comma-separated filter such as `queued,processing`."""
    statuses = [value.strip() for value in (status or "").split(",")]
    statuses = [value for value in statuses if value]
    try:
        account_id = getattr(request.state, "principal", None)
        jobs = (request.app.state.service.account_jobs(account_id, statuses)
                if account_id else request.app.state.service.owner_jobs(owner or "", statuses))
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(jobs_payload(jobs, contract_of(request)))


# -- archiving clips -----------------------------------------------------
# The app archives a clip from its gallery; it is hidden everywhere at once
# and stays restorable from the app's settings until its account is deleted.
# `owner` must be the uploader, exactly as with /v1/me/scenes and /v1/jobs.


@router.delete("/v1/jobs/{job_id}", status_code=204)
def remove_job(request: Request, job_id: str, owner: Optional[str] = None) -> Response:
    """Archive one of this owner's clips (idempotent)."""
    try:
        account_id = getattr(request.state, "principal", None)
        if account_id:
            request.app.state.service.remove_for_account(job_id, account_id)
        else:
            if owner is None:
                raise HTTPException(status_code=422, detail="owner is required")
            request.app.state.service.remove(job_id, owner or "")
    except KeyError:
        raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return Response(status_code=204)


@router.get("/v1/me/trash")
def my_trash(request: Request, owner: Optional[str] = None) -> Response:
    """This owner's archived clips with their archive metadata."""
    try:
        account_id = getattr(request.state, "principal", None)
        entries = (request.app.state.service.trash_for_account(account_id)
                   if account_id else request.app.state.service.trash(owner or ""))
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(trash_payload(entries, contract_of(request)))


@router.post("/v1/jobs/{job_id}/restore")
def restore_job(request: Request, job_id: str, owner: Optional[str] = None) -> Response:
    """Bring an archived clip back (idempotent)."""
    try:
        account_id = getattr(request.state, "principal", None)
        job = (request.app.state.service.restore_for_account(job_id, account_id)
               if account_id else request.app.state.service.restore(job_id, owner if owner is not None else ""))
    except KeyError:
        raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(job_payload(job, contract_of(request)))


@router.get("/v1/jobs/{job_id}/events")
async def job_events(request: Request, job_id: str) -> StreamingResponse:
    """Replay complete job snapshots until a terminal state or a short timeout."""
    account_id = getattr(request.state, "principal", None)
    if account_id:
        initial = request.app.state.service.get_for_account(job_id, account_id)
    else:
        with request.app.state.database.read() as con:
            row = con.execute("SELECT account_id FROM jobs WHERE id=?", (job_id,)).fetchone()
        if row is not None and row["account_id"]:
            raise HTTPException(status_code=401, detail="Authentication required")
        initial = request.app.state.service.get(job_id)
    if initial is None:
        raise HTTPException(status_code=404, detail="Job not found")

    async def stream():
        last = None
        deadline = asyncio.get_running_loop().time() + 300
        while asyncio.get_running_loop().time() < deadline:
            job = (request.app.state.service.get_for_account(job_id, account_id)
                   if account_id else request.app.state.service.get(job_id))
            if job is None:
                return
            payload = json.dumps(job_payload(job, contract_of(request)), separators=(",", ":"))
            if payload != last:
                yield f"event: job\ndata: {payload}\n\n"
                last = payload
            if job.status in {"ready", "failed", "cancelled"}:
                return
            await asyncio.sleep(0.25)
    return StreamingResponse(stream(), media_type="text/event-stream", headers={"Cache-Control": "no-store", "X-Accel-Buffering": "no"})


@router.api_route("/media/{format}/{sample_id}/{filename}", methods=["GET", "HEAD"])
def media(request: Request, format: str, sample_id: str, filename: str) -> Response:
    path = resolve_file(request.app.state.settings.media_root, format, sample_id, filename)
    return file_response(path, request.method, request.headers.get("range"))


# -- the noway.video web surface ------------------------------------------
# Share pages come after the API routes so /v1 and /media are never shadowed.


@router.get("/", response_class=HTMLResponse)
def landing(request: Request) -> HTMLResponse:
    settings = request.app.state.settings
    page = settings.web_root / "index.html"
    if not page.is_file():
        raise HTTPException(status_code=404, detail="Landing page not found")
    return HTMLResponse(render_landing(page.read_text(encoding="utf-8"), settings.share_base_url))


@router.get("/{code}", response_model=None)
def share_page(request: Request, code: str) -> Response:
    """Open Graph page for a share link, or its JSON when a client asks for it.

    Bots (iMessage, WhatsApp, Telegram, Slack, ...) read the OG tags; the app
    opens the noway:// deep link; browsers get the same page as a fallback.
    """
    if not _is_share_code(code):
        raise HTTPException(status_code=404, detail="Not found")
    share = request.app.state.service.share(code)
    if share is None:
        raise HTTPException(status_code=404, detail="Share not found")
    settings = request.app.state.settings
    if _wants_json(request):
        return JSONResponse(share_payload(share, contract_of(request)))
    scene = share.scene
    template = (settings.web_root / "share.html")
    if not template.is_file():
        raise HTTPException(status_code=404, detail="Share page template not found")
    return HTMLResponse(
        render_share_page(
            template.read_text(encoding="utf-8"),
            share=share,
            scene=scene,
            origin=settings.share_base_url,
            icon_url=f"{settings.share_base_url}/assets/icon.png",
        )
    )


@router.get("/assets/{filename}")
def web_asset(request: Request, filename: str) -> Response:
    if "/" in filename or filename.startswith("."):
        raise HTTPException(status_code=404, detail="Not found")
    root = (request.app.state.settings.web_root / "assets").resolve()
    path = (root / filename).resolve()
    if path.parent != root or not path.is_file():
        raise HTTPException(status_code=404, detail="Not found")
    return FileResponse(path)


def _is_share_code(code: str) -> bool:
    return re.fullmatch(SHARE_CODE_PATTERN, code) is not None


def _wants_json(request: Request) -> bool:
    accept = request.headers.get("accept", "")
    return "application/json" in accept and "text/html" not in accept
