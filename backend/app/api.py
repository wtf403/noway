"""HTTP v1 routes."""

from __future__ import annotations

import re
from datetime import datetime, timezone
from typing import Optional

from fastapi import APIRouter, File, Form, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, Response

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
from .service import PIPELINES, DEFAULT_PIPELINE, SHARE_CODE_PATTERN, JobCapacityError, ShareError, UploadError
from .share_page import render_landing, render_share_page

router = APIRouter()


@router.get("/health", response_model=Health)
def health(request: Request) -> Health:
    """Liveness probe: {"status": "ok", "mode": "mock"}."""
    return Health(mode=request.app.state.settings.processing_mode)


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
def my_scenes(request: Request, owner: str) -> Response:
    """Scenes uploaded by one owner (the client id the app stores)."""
    try:
        scenes = request.app.state.service.owner_scenes(owner)
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(scenes_payload(scenes, contract_of(request)))


@router.get("/v1/scenes/{scene_id}")
def scene(request: Request, scene_id: str) -> Response:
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
    job = request.app.state.service.get(job_id)
    if job is None:
        raise HTTPException(status_code=404, detail="Job not found")
    return JSONResponse(job_payload(job, contract_of(request)))


@router.post("/v1/jobs/{job_id}/cancel")
def cancel_job(request: Request, job_id: str) -> Response:
    """Stop a queued or processing job; idempotent for an already cancelled one."""
    try:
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
        job = request.app.state.service.retry(job_id)
    except KeyError:
        raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(job_payload(job, contract_of(request)))


@router.get("/v1/jobs")
def list_jobs(
    request: Request,
    owner: str,
    status: Optional[str] = None,
) -> Response:
    """Jobs uploaded by one owner, so the app can show what is really
    preparing instead of guessing from its local cache. `status` is a
    comma-separated filter such as `queued,processing`."""
    statuses = [value.strip() for value in (status or "").split(",")]
    statuses = [value for value in statuses if value]
    try:
        jobs = request.app.state.service.owner_jobs(owner, statuses)
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(jobs_payload(jobs, contract_of(request)))


# -- archiving clips -----------------------------------------------------
# The app archives a clip from its gallery; it is hidden everywhere at once
# and stays restorable from the app's settings until its account is deleted.
# `owner` must be the uploader, exactly as with /v1/me/scenes and /v1/jobs.


@router.delete("/v1/jobs/{job_id}", status_code=204)
def remove_job(request: Request, job_id: str, owner: str) -> Response:
    """Archive one of this owner's clips (idempotent)."""
    try:
        request.app.state.service.remove(job_id, owner)
    except KeyError:
        raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return Response(status_code=204)


@router.get("/v1/me/trash")
def my_trash(request: Request, owner: str) -> Response:
    """This owner's archived clips with their archive metadata."""
    try:
        entries = request.app.state.service.trash(owner)
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(trash_payload(entries, contract_of(request)))


@router.post("/v1/jobs/{job_id}/restore")
def restore_job(request: Request, job_id: str, owner: str) -> Response:
    """Bring an archived clip back (idempotent)."""
    try:
        job = request.app.state.service.restore(job_id, owner)
    except KeyError:
        raise HTTPException(status_code=404, detail="Job not found") from None
    except UploadError as exc:
        raise HTTPException(status_code=exc.status, detail=str(exc)) from exc
    return JSONResponse(job_payload(job, contract_of(request)))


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
