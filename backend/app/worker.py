"""Authenticated external worker queue and atomic result publication.

This module does not perform GPU inference. A worker owns one expiring lease.
"""
from __future__ import annotations

import hashlib
import json
import math
import os
import signal
import subprocess
import sys
import threading
import re
import secrets
import shutil
import stat
import tempfile
import time
import zipfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

from fastapi import APIRouter, Depends, File, Form, Header, HTTPException, Request, UploadFile
from fastapi.responses import Response
from pydantic import BaseModel, Field

from .config import DEPTH_FORMAT, MP4_FORMAT, SUPPORTED_FORMATS
from .media import file_response
from .service import isoformat, utcnow, PIPELINES, DEFAULT_PIPELINE

router = APIRouter()
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,254}\Z")


def digest_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def reject(message: str, status: int = 400):
    raise HTTPException(status_code=status, detail=message)


def authenticate(request: Request, authorization: str = Header("")):
    settings = request.app.state.settings
    if settings.processing_mode != "external":
        reject("External worker mode is disabled", 404)
    if not secrets.compare_digest(authorization.encode(), f"Bearer {settings.worker_token}".encode()):
        reject("Worker authentication required", 401)


def token_hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def lease(connection, job_id: str, token: str):
    row = connection.execute(
        "SELECT l.*, j.status, j.format, j.pipeline FROM worker_leases l JOIN jobs j ON j.id=l.job_id WHERE l.job_id=?",
        (job_id,),
    ).fetchone()
    if (row is None or row["status"] != "processing" or row["expires_at"] <= time.time()
            or not secrets.compare_digest(row["token_hash"], token_hash(token))):
        reject("Lease expired, lost or unknown", 409)
    return row


def expiry_text(value: float) -> str:
    return datetime.fromtimestamp(value, timezone.utc).isoformat()


class Claim(BaseModel):
    worker_id: str = Field(min_length=1, max_length=128)
    #: A worker may advertise several formats; the bound is on count, not on
    #: which formats the deployment supports.
    formats: list[str] = Field(default_factory=lambda: list(SUPPORTED_FORMATS), min_length=1, max_length=8)
    pipelines: list[str] = Field(default_factory=list, max_length=4)
    #: Optional: claim this specific queued job (selected trial dispatch).
    #: If it is not eligible the claim returns 204, never a different job.
    job_id: Optional[str] = Field(default=None, min_length=1, max_length=64)
    # Paired, internal dispatch identity. Never accepted for an implicit FIFO claim.
    dispatch_generation: Optional[int] = Field(default=None, strict=True, ge=1, le=2**63 - 1)
    dispatch_reservation_id: Optional[str] = Field(default=None, strict=True, min_length=32, max_length=32, pattern=r"^[0-9a-f]{32}$")
    #: An original-video fixture worker must claim exactly one explicit MP4
    #: job. It never claims a batch: no GPU allocation is implied for MP4.
    #: The batch filter itself lives in dispatch-owned code.


class Heartbeat(BaseModel):
    lease_token: str = Field(min_length=1, max_length=256)
    progress: float = Field(default=0, ge=0, lt=1, allow_inf_nan=False)


class Failure(BaseModel):
    lease_token: str = Field(min_length=1, max_length=256)
    error: str = Field(min_length=1, max_length=2000)


@router.post("/v1/worker/claim", dependencies=[Depends(authenticate)])
def claim(request: Request, body: Claim):
    bound = body.dispatch_generation is not None or body.dispatch_reservation_id is not None
    if bound and (body.job_id is None or body.dispatch_generation is None or body.dispatch_reservation_id is None):
        reject("Dispatch claim requires an explicit job and complete reservation identity", 422)
    if MP4_FORMAT in body.formats:
        if body.formats != [MP4_FORMAT] or body.job_id is None:
            reject("Original-video workers require one explicit MP4 job", 422)
        if MP4_FORMAT not in request.app.state.settings.enabled_formats:
            reject("Original-video capture is not enabled", 422)
    if len(set(body.formats)) != len(body.formats):
        reject("Duplicate format capability", 422)
    if any(fmt not in request.app.state.settings.enabled_formats for fmt in body.formats):
        reject("Unsupported format", 422)
    pipelines = body.pipelines or [DEFAULT_PIPELINE[fmt] for fmt in body.formats]
    if len(set(pipelines)) != len(pipelines):
        reject("Duplicate pipeline capability", 422)
    if any(p not in {p for fmt in body.formats for p in PIPELINES[fmt]} for p in pipelines):
        reject("Unsupported pipeline capability for requested formats", 422)
    db = request.app.state.database
    now = time.time()
    expires = now + request.app.state.settings.lease_seconds
    token = secrets.token_urlsafe(32)
    with db.transaction() as con:
        # Legacy/manual workers may only claim jobs which have never been
        # dispatched. A previous or ambiguous reservation cannot downgrade to
        # legacy after a launch failure, retry, or a migration.
        legacy = """typeof(j.dispatch_generation)='integer' AND j.dispatch_generation=0
                    AND j.dispatch_reservation_id IS NULL AND j.dispatched_at IS NULL
                    AND j.dispatch_requested=0 AND j.attempts=0
                    AND (j.dispatch_claimed_generation IS NULL
                         OR (typeof(j.dispatch_claimed_generation)='integer' AND j.dispatch_claimed_generation=0))"""
        if not bound:
            # Existing manual worker lease retry behavior, only within its own
            # legacy scope. A dispatched lease is recovered by the dispatcher,
            # then requires a new reservation generation.
            legacy_recovery = legacy.replace("j.", "")
            selected_recovery = " AND id=?" if body.job_id is not None else ""
            con.execute(f"""UPDATE jobs SET status='queued',progress=0,updated_at=?
                            WHERE status='processing' AND {legacy_recovery}{selected_recovery}
                            AND id IN (SELECT job_id FROM worker_leases WHERE expires_at<=?)""",
                        [isoformat(utcnow())] + ([body.job_id] if body.job_id is not None else []) + [now])
        slots = ",".join("?" for _ in body.formats)
        pipes = ",".join("?" for _ in pipelines)
        selected = " AND j.id=?" if body.job_id is not None else ""
        if bound:
            identity = """typeof(j.dispatch_generation)='integer' AND j.dispatch_generation=?
                     AND j.dispatch_reservation_id=? AND j.dispatched_at IS NOT NULL
                     AND (j.next_attempt_at IS NULL OR j.next_attempt_at <= ?)
                     AND (j.dispatch_claimed_generation IS NULL OR
                          (typeof(j.dispatch_claimed_generation)='integer'
                           AND j.dispatch_claimed_generation>=0
                           AND j.dispatch_claimed_generation<j.dispatch_generation))
                     AND NOT EXISTS (SELECT 1 FROM worker_leases l WHERE l.job_id=j.id)
                     AND NOT EXISTS (SELECT 1 FROM worker_results r WHERE r.job_id=j.id)"""
            identity_args = [body.dispatch_generation, body.dispatch_reservation_id, now]
        else:
            identity, identity_args = legacy, []
        # Selection and consumption are under the same BEGIN IMMEDIATE. A
        # wrong or obsolete bound request returns idle without mutating rows.
        row = con.execute(f"""SELECT j.id,j.format,j.pipeline,u.sha256,u.size FROM jobs j JOIN uploads u ON u.job_id=j.id
                              WHERE j.status='queued' AND j.deleted_at IS NULL AND j.seed_demo=0
                              AND j.format IN ({slots}) AND j.pipeline IN ({pipes}){selected}
                              AND {identity}
                              ORDER BY j.created_at,j.id LIMIT 1""",
                          body.formats + pipelines + ([body.job_id] if body.job_id is not None else []) + identity_args).fetchone()
        if row is None:
            return Response(status_code=204)
        con.execute("""INSERT INTO worker_leases(job_id,token_hash,worker_id,expires_at,attempt)
                       VALUES(?,?,?,?,1) ON CONFLICT(job_id) DO UPDATE SET
                       token_hash=excluded.token_hash,worker_id=excluded.worker_id,
                       expires_at=excluded.expires_at,attempt=worker_leases.attempt+1""",
                    (row["id"], token_hash(token), body.worker_id, expires))
        # Consumption is durable in the same transaction as the lease. For
        # bound claims, the selected row matched the exact committed identity.
        con.execute("""UPDATE jobs SET status='processing',progress=0,updated_at=?,
                    dispatch_claimed_generation=dispatch_generation WHERE id=?""",
                    (isoformat(utcnow()), row["id"]))
        attempt = con.execute("SELECT attempt FROM worker_leases WHERE job_id=?", (row["id"],)).fetchone()[0]
    result = {"job_id": row["id"], "format": row["format"], "pipeline": row["pipeline"], "research_only": row["pipeline"] == "sharp-splat-v1", "lease_token": token,
            "lease_expires_at": expiry_text(expires), "attempt": attempt,
            "source": {"url": f"/v1/worker/jobs/{row['id']}/source", "sha256": row["sha256"], "size": row["size"]}}
    # Echo only to the already authenticated worker; old servers omitting the
    # identity can never be treated as accepting the bound protocol.
    if bound:
        result.update(dispatch_generation=body.dispatch_generation,
                      dispatch_reservation_id=body.dispatch_reservation_id)
    return result


@router.post("/v1/worker/jobs/{job_id}/heartbeat", dependencies=[Depends(authenticate)])
def heartbeat(request: Request, job_id: str, body: Heartbeat):
    expires = time.time() + request.app.state.settings.lease_seconds
    with request.app.state.database.transaction() as con:
        lease(con, job_id, body.lease_token)
        con.execute("UPDATE worker_leases SET expires_at=? WHERE job_id=?", (expires, job_id))
        con.execute("UPDATE jobs SET progress=MAX(progress,?),updated_at=? WHERE id=?",
                    (body.progress, isoformat(utcnow()), job_id))
    return {"lease_expires_at": expiry_text(expires)}


@router.api_route("/v1/worker/jobs/{job_id}/source", methods=["GET", "HEAD"], dependencies=[Depends(authenticate)])
def source(request: Request, job_id: str, x_lease_token: str = Header("")):
    with request.app.state.database.read() as con:
        lease(con, job_id, x_lease_token)
        row = con.execute("SELECT path FROM uploads WHERE job_id=?", (job_id,)).fetchone()
    if row is None or not Path(row["path"]).is_file():
        reject("Upload missing", 404)
    response = file_response(Path(row["path"]), request.method, request.headers.get("range"))
    response.headers["Cache-Control"] = "no-store"
    return response


@router.post("/v1/worker/jobs/{job_id}/fail", dependencies=[Depends(authenticate)])
def fail(request: Request, job_id: str, body: Failure):
    with request.app.state.database.transaction() as con:
        lease(con, job_id, body.lease_token)
        now = isoformat(utcnow())
        # Never echo credential values even if a worker accidentally puts them in an error.
        error = body.error.replace(body.lease_token, "[redacted]").replace(request.app.state.settings.worker_token, "[redacted]")
        con.execute("UPDATE jobs SET status='failed',error=?,finished_at=?,updated_at=? WHERE id=?",
                    (error, now, now, job_id))
    return request.app.state.service.get(job_id)


def unpack(bundle, target: Path, settings):
    try:
        with zipfile.ZipFile(bundle) as archive:
            infos = archive.infolist()
            if not infos or len(infos) > settings.max_result_files:
                reject("Invalid result file count", 413)
            if sum(item.file_size for item in infos) > settings.max_result_bytes:
                reject("Expanded result exceeds limit", 413)
            names = set()
            total = 0
            for item in infos:
                if not NAME.fullmatch(item.filename) or ".." in item.filename or item.filename in names:
                    reject("Result must contain unique simple filenames")
                mode = item.external_attr >> 16
                if item.is_dir() or stat.S_ISLNK(mode) or (stat.S_IFMT(mode) not in (0, stat.S_IFREG)):
                    reject("Result contains non-regular file")
                if item.flag_bits & 1:
                    reject("Encrypted ZIP is not supported")
                names.add(item.filename)
                with archive.open(item) as src, (target / item.filename).open("xb") as dst:
                    while chunk := src.read(1024 * 1024):
                        total += len(chunk)
                        if total > settings.max_result_bytes:
                            reject("Expanded result exceeds limit", 413)
                        dst.write(chunk)
    except (zipfile.BadZipFile, RuntimeError, NotImplementedError, EOFError) as exc:
        reject(f"Invalid ZIP: {type(exc).__name__}")


def validate(target: Path, fmt: str) -> tuple[str, str, dict]:
    manifest_name = "manifest.json" if fmt == DEPTH_FORMAT else "sequence.json"
    path = target / manifest_name
    if not path.is_file() or path.stat().st_size > 4 * 1024 * 1024:
        reject("Missing or oversized manifest")
    try:
        manifest = json.loads(path.read_text())
    except (ValueError, UnicodeError):
        reject("Invalid manifest JSON")
    if not isinstance(manifest, dict) or type(manifest.get("version")) is not int or manifest["version"] != 1:
        reject("Manifest version must be 1")

    def number(key, positive=True):
        value = manifest.get(key)
        if type(value) not in (int, float) or not math.isfinite(value) or (positive and value <= 0):
            reject(f"Invalid manifest {key}")
        return value

    def reference(value):
        if not isinstance(value, str) or not NAME.fullmatch(value) or ".." in value:
            reject("Manifest references must be simple filenames")
        if value in ("manifest.json", "sequence.json", "receipt.json", "result.json"):
            reject("Manifest/media filename collision")
        file = target / value
        if not file.is_file() or file.stat().st_size == 0:
            reject("Manifest references missing or empty file")
        return value

    duration = number("duration")
    fps = number("fps")
    if duration > 600 or fps > 240:
        reject("Result exceeds duration/fps validation limits", 413)
    for key in (("width", "height", "frameCount") if fmt == DEPTH_FORMAT else ("width", "height")):
        if type(manifest.get(key)) is not int or manifest[key] <= 0:
            reject(f"Invalid manifest {key}")
    if manifest["width"] > 8192 or manifest["height"] > 8192 or manifest.get("frameCount", 1) > 144000:
        reject("Result exceeds geometry/frame validation limits", 413)
    if not isinstance(manifest.get("title"), str):
        reject("Manifest title is required")
    source_name = reference(manifest.get("source") if fmt == DEPTH_FORMAT else manifest.get("video"))
    expected = manifest.get("sourceSHA256")
    if not isinstance(expected, str) or not re.fullmatch("[0-9a-f]{64}", expected) or digest_file(target / source_name) != expected:
        reject("sourceSHA256 mismatch or missing")
    if fmt == DEPTH_FORMAT:
        required = {"depthEncoding": "uint10_luma_inverse_normalized", "depthScaling": "luma/1023",
                    "colorRange": "pc", "depthBits": 10, "metricCalibration": False}
        if any(manifest.get(key) != value or type(manifest.get(key)) is not type(value) for key, value in required.items()):
            reject("Unsupported depth encoding/calibration")
        if manifest.get("depthCodec") != "hevc_main10_lossless":
            reject("Unsupported depth codec")
        if manifest["width"] <= 1 or manifest["height"] <= 1:
            reject("Invalid depth dimensions")
        source_duration = number("sourceDuration")
        if abs(duration - manifest["frameCount"] / manifest["fps"]) > max(1 / manifest["fps"], .01):
            reject("Depth clock/frameCount mismatch")
        if abs(source_duration - duration) > max(2 / manifest["fps"], .02) + 1e-6:
            reject("Source/depth clock mismatch")
        near, far = number("nearMeters"), number("farMeters")
        if far <= near:
            reject("Invalid depth relief bounds")
        number("referenceDistance")
        if number("maxOffset") > .1:
            reject("Invalid maxOffset")
        if number("depthRangeHigh", False) <= number("depthRangeLow", False):
            reject("Invalid normalization bounds")
        if not isinstance(manifest.get("depthModel"), str) or not manifest["depthModel"].strip():
            reject("depthModel is required")
        depth_name = reference(manifest.get("depth"))
        if depth_name == source_name:
            reject("Depth/source filename collision")
        layers = [manifest.get(key) for key in ("foregroundAlpha", "background", "backgroundDepth")]
        if any(value is not None for value in layers):
            layer_names = [reference(value) for value in layers]
            if len(set(layer_names + [depth_name, source_name])) != 5:
                reject("Layer filename collision")
    else:
        if manifest.get("format") != "splat32" or manifest.get("coordinateSystem") != "opencv":
            reject("Unsupported splat format or coordinates")
        number("focalLength")
        frames = manifest.get("frames")
        if not isinstance(frames, list) or not frames or ("frameCount" in manifest and len(frames) != manifest["frameCount"]):
            reject("Invalid splat frames")
        previous = -1
        files = set()
        for index, frame in enumerate(frames):
            if not isinstance(frame, dict):
                reject("Invalid splat frame")
            moment = frame.get("time")
            if (type(moment) not in (int, float) or not math.isfinite(moment) or moment < 0
                    or moment >= duration or moment <= previous or (index == 0 and moment != 0)):
                reject("Invalid splat frame time")
            previous = moment
            name = reference(frame.get("file"))
            file = target / name
            if name == source_name or name in files or file.stat().st_size % 32:
                reject("Invalid splat file or collision")
            files.add(name)
            if ("bytes" in frame and frame["bytes"] != file.stat().st_size) or ("sha256" in frame and frame["sha256"] != digest_file(file)):
                reject("Splat frame size/hash mismatch")
    return manifest_name, source_name, manifest


def validate_mp4(target: Path) -> tuple[str, str, dict]:
    """Validate an ordinary-MP4 bundle without relaxing spatial validation.

    Superseded for publication by the source-only contract below (the worker
    returns only the original `source.mp4` and the server writes the
    manifest); kept as a standalone strict checker for a worker-supplied
    manifest. Never used for a spatial job.
    """
    path = target / "manifest.json"
    if not path.is_file() or path.stat().st_size > 64 * 1024:
        reject("Missing or oversized MP4 manifest")
    try:
        manifest = json.loads(path.read_text())
    except (ValueError, UnicodeError):
        reject("Invalid MP4 manifest JSON")
    if not isinstance(manifest, dict):
        reject("Invalid MP4 manifest")
    if type(manifest.get("version")) is not int or manifest["version"] != 1:
        reject("MP4 manifest version must be 1")
    if manifest.get("format") != MP4_FORMAT:
        reject("MP4 manifest format must be mp4-v1")
    if manifest.get("source") != "source.mp4":
        reject("MP4 manifest source must be source.mp4")
    size = manifest.get("source_bytes")
    if type(size) is not int or size <= 0:
        reject("Invalid MP4 manifest source_bytes")
    expected = manifest.get("source_sha256")
    if not isinstance(expected, str) or not re.fullmatch("[0-9a-f]{64}", expected):
        reject("Invalid MP4 manifest source_sha256")
    source = target / "source.mp4"
    if not source.is_file() or source.is_symlink() or source.stat().st_size != size:
        reject("MP4 source size mismatch or missing")
    if digest_file(source) != expected:
        reject("MP4 sourceSHA256 mismatch")
    # Provenance is explicit and mandatory: a trial passthrough must never be
    # able to arrive looking like a non-mock result.
    mock = manifest.get("mock")
    provenance = manifest.get("provenance")
    if type(mock) is not bool:
        reject("MP4 manifest mock must be a boolean")
    if not isinstance(provenance, str) or not provenance.strip():
        reject("MP4 manifest provenance is required")
    if mock and provenance != "mock-passthrough":
        reject("A mock MP4 result must declare provenance mock-passthrough")
    if not mock and provenance == "mock-passthrough":
        reject("A non-mock MP4 result cannot declare mock provenance")
    return "manifest.json", "source.mp4", manifest


def publish_mp4(staging: Path, original_sha256: str, pipeline: str) -> tuple[str, str, dict]:
    """Publish a source-only MP4 result: the exact original upload, nothing else.

    The worker returns a ZIP containing only `source.mp4`. Its bytes must equal
    the upload the user made (same SHA-256), so no worker can substitute,
    transcode or truncate the movie. The server then writes the manifest, so
    the app-facing decoder fields are authoritative and cannot be spoofed by a
    worker. Mock provenance comes from the job's pipeline, not from the worker.
    """
    names = {item.name for item in staging.iterdir()}
    if names != {"source.mp4"}:
        reject("Original MP4 result must contain only source.mp4")
    source = staging / "source.mp4"
    if not source.is_file() or source.is_symlink():
        reject("Original MP4 result must be a regular source.mp4")
    size = source.stat().st_size
    if size <= 0:
        reject("Original MP4 result is empty")
    actual = digest_file(source)
    if not secrets.compare_digest(actual, original_sha256):
        reject("Returned MP4 does not match the original upload")
    mock = pipeline == "mp4-passthrough-v1"
    manifest = {
        "version": 1, "format": "mp4-v1", "source": "source.mp4",
        "source_bytes": size, "source_sha256": original_sha256,
        "mock": mock, "provenance": "mock-passthrough" if mock else "worker-passthrough",
    }
    (staging / "manifest.json").write_text(json.dumps(manifest, indent=2))
    return "manifest.json", "source.mp4", manifest


def probe_mp4(path: Path, timeout: int) -> dict:
    """Bounded probe and full decode of a passthrough MP4.

    The spatial validator is deliberately not used here: an ordinary movie has
    no depth/splat manifest, and its checks must not be relaxed to fit one.
    ffprobe alone accepts a truncated file whose header parses, so the whole
    stream is decoded to the null muxer under the same timeout.
    """
    try:
        completed = subprocess.run(
            ["ffprobe", "-v", "error",
             "-show_entries", "stream=width,height,avg_frame_rate,codec_type,side_data_list:format=duration",
             "-of", "json", str(path)],
            capture_output=True, text=True, timeout=timeout, check=False,
        )
    except (subprocess.TimeoutExpired, OSError):
        reject("MP4 probe timed out or ffprobe is unavailable", 503)
    if completed.returncode != 0 or len(completed.stdout) > 1024 * 1024:
        reject("MP4 is not readable media", 422)
    try:
        data = json.loads(completed.stdout)
        streams = data.get("streams", [])
        videos = [stream for stream in streams if stream.get("codec_type") == "video"]
        if len(videos) != 1:
            reject("MP4 must contain exactly one video stream", 422)
        stream = videos[0]
        width, height = stream.get("width"), stream.get("height")
        if type(width) is not int or type(height) is not int or not (
                1 <= width <= 8192 and 1 <= height <= 8192 and width * height <= 8192 * 4320):
            reject("MP4 geometry exceeds validation bounds", 422)
        for side in stream.get("side_data_list", []) or []:
            rotation = float(side.get("rotation", 0))
            if not math.isfinite(rotation) or abs(rotation) % 360 > .001:
                reject("Bake display rotation into pixels before publication", 422)
        duration = data.get("format", {}).get("duration")
        if duration is None:
            reject("MP4 duration is required", 422)
        duration = float(duration)
        if not math.isfinite(duration) or not 0 < duration <= 600:
            reject("MP4 duration exceeds validation bounds", 422)
        ratio = (stream.get("avg_frame_rate") or "0/1").split("/")
        fps = float(ratio[0]) / float(ratio[1]) if len(ratio) == 2 and float(ratio[1]) else 0.0
        if not math.isfinite(fps) or not 0 < fps <= 240:
            reject("MP4 fps exceeds validation bounds", 422)
    except (ValueError, TypeError, KeyError, ZeroDivisionError):
        reject("MP4 probe returned invalid metadata", 422)
    try:
        decoded = subprocess.run(
            ["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-i", str(path),
             "-map", "0:v:0", "-f", "null", "-"],
            capture_output=True, text=True, timeout=timeout, check=False,
        )
    except (subprocess.TimeoutExpired, OSError):
        reject("MP4 decode timed out or ffmpeg is unavailable", 503)
    if decoded.returncode != 0 or decoded.stderr.strip():
        reject("MP4 does not decode cleanly", 422)
    return {"ok": True, "kind": "mp4", "width": width, "height": height,
            "duration": duration,
            "fps": round(fps, 6),
            "decoded": True,
            "limitations": ["Structural decode only; no perceptual quality certification."]}


# Bounded synchronous route runs in FastAPI's worker thread pool, never its event loop.
_VALIDATION_SLOTS = threading.BoundedSemaphore(2)


def validate_media(directory: Path, settings) -> dict:
    validator = Path(__file__).resolve().parents[1] / "validation" / "validate.py"
    if not validator.is_file():
        reject("Media validator is unavailable", 503)
    if not _VALIDATION_SLOTS.acquire(blocking=False):
        reject("Media validation capacity reached; retry with active lease", 503)
    try:
        # Set limits in a fresh interpreter, not a preexec_fn in the threaded server.
        wrapper = ("import resource,runpy,sys; "
                   f"resource.setrlimit(resource.RLIMIT_CPU, ({settings.validation_timeout}, {settings.validation_timeout})); "
                   "resource.setrlimit(resource.RLIMIT_FSIZE, (4194304, 4194304)); "
                   "resource.setrlimit(resource.RLIMIT_NOFILE, (128, 128)); "
                   "sys.platform == 'darwin' or resource.setrlimit(resource.RLIMIT_DATA, (min(1073741824, resource.getrlimit(resource.RLIMIT_DATA)[1]), resource.getrlimit(resource.RLIMIT_DATA)[1])); "
                   "p=sys.argv.pop(1); runpy.run_path(p,run_name='__main__')")
        with tempfile.TemporaryFile() as output, tempfile.TemporaryFile() as errors:
            process = subprocess.Popen([sys.executable, "-c", wrapper, str(validator), str(directory)],
                                       stdout=output, stderr=errors, start_new_session=True)
            try:
                code = process.wait(timeout=settings.validation_timeout)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                reject("Media validation timed out", 422)
            output.seek(0)
            raw = output.read(4 * 1024 * 1024 + 1)
            try:
                report = json.loads(raw)
            except (ValueError, UnicodeError):
                reject("Media validation failed without valid report", 422)
            if code != 0 or not isinstance(report, dict) or report.get("ok") is not True:
                reject("Decoded media validation failed", 422)
            return report
    finally:
        _VALIDATION_SLOTS.release()


@router.post("/v1/worker/jobs/{job_id}/result", dependencies=[Depends(authenticate)])
def result(request: Request, job_id: str, lease_token: str = Form(...), bundle: UploadFile = File(...)):
    settings = request.app.state.settings
    db = request.app.state.database
    staging = None
    try:
        with db.read() as con:
            current = lease(con, job_id, lease_token)
            fmt = current["format"]
            pipeline = current["pipeline"]
            original = con.execute("SELECT sha256 FROM uploads WHERE job_id=?", (job_id,)).fetchone()[0]
        # The compressed archive is bounded too. Starlette spools multipart data to disk.
        bundle.file.seek(0, 2)
        if bundle.file.tell() > settings.max_result_bytes:
            reject("Result archive exceeds limit", 413)
        bundle.file.seek(0)
        staging = Path(tempfile.mkdtemp(prefix=".incoming-", dir=settings.result_dir))
        unpack(bundle.file, staging, settings)
        if fmt == MP4_FORMAT:
            manifest_name, source_name, manifest = publish_mp4(staging, original, pipeline)
            validation_report = probe_mp4(staging / source_name, settings.validation_timeout)
        else:
            manifest_name, source_name, manifest = validate(staging, fmt)
            validation_report = validate_media(staging, settings)
        receipt = {"pipeline": pipeline, "research_only": pipeline == "sharp-splat-v1", "validation": validation_report, "schema_version": 1, "job_id": job_id, "original_upload_sha256": original,
                   "source_sha256": (manifest["source_sha256"] if fmt == MP4_FORMAT else manifest["sourceSHA256"]),
                   "received_at": isoformat(utcnow()),
                   "artifacts": {p.name: {"bytes": p.stat().st_size, "sha256": digest_file(p)} for p in staging.iterdir()}}
        if fmt == MP4_FORMAT:
            # The server's provenance (from the job pipeline) travels with the
            # result so a mock passthrough is never presented as GPU work.
            receipt["output_kind"] = "mp4"
            receipt["mock"] = manifest["mock"]
            receipt["provenance"] = manifest["provenance"]
        # Server receipt is authoritative; reject worker attempts to override it.
        if (staging / "receipt.json").exists():
            reject("receipt.json is reserved")
        (staging / "receipt.json").write_text(json.dumps(receipt, indent=2))
        final = settings.result_dir / job_id
        with db.transaction() as con:
            lease(con, job_id, lease_token)  # expiry/reassignment during upload/validation
            if final.exists():
                shutil.rmtree(final)  # orphan from interrupted publish; no ready row exists
            staging.rename(final)
            staging = None
            con.execute("INSERT INTO worker_results(job_id,manifest_file,source_file,receipt) VALUES(?,?,?,?)",
                        (job_id, manifest_name, source_name, json.dumps(receipt)))
            now = isoformat(utcnow())
            con.execute("""UPDATE jobs SET status='ready',progress=1,scene_id=?,sample_id=NULL,error=NULL,
                           ready_at=?,finished_at=?,updated_at=? WHERE id=?""", (f"job-{job_id}", now, now, now, job_id))
        return request.app.state.service.get(job_id)
    finally:
        bundle.file.close()
        if staging:
            shutil.rmtree(staging, ignore_errors=True)


@router.api_route("/results/{job_id}/{filename}", methods=["GET", "HEAD"])
def result_media(request: Request, job_id: str, filename: str):
    if not NAME.fullmatch(filename) or ".." in filename or not re.fullmatch(r"[0-9a-f-]{36}", job_id):
        reject("Not found", 404)
    with request.app.state.database.read() as con:
        row = con.execute("SELECT r.receipt,j.account_id FROM worker_results r JOIN jobs j ON j.id=r.job_id WHERE r.job_id=? AND j.status='ready'", (job_id,)).fetchone()
    if row is not None and row["account_id"]:
        from .auth import session_principal
        if session_principal(request) != row["account_id"]:
            reject("Authentication required", 401)
    if row is None:
        reject("Not found", 404)
    artifacts = json.loads(row["receipt"])["artifacts"]
    if filename not in artifacts and filename != "receipt.json":
        reject("Not found", 404)
    path = request.app.state.settings.result_dir / job_id / filename
    if not path.is_file() or path.is_symlink():
        reject("Not found", 404)
    return file_response(path, request.method, request.headers.get("range"))
