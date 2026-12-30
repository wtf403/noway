"""Job lifecycle: submission, idempotency, simulated processing and scenes."""

from __future__ import annotations

import hashlib
import logging
import math
import secrets
import shutil
import sqlite3
import string
import threading
import uuid
from dataclasses import dataclass, replace
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import BinaryIO, Iterable, Optional, Tuple

from .config import SUPPORTED_FORMATS, Settings
from .db import Database
from .descriptions import describe
from .models import Job, Scene, Share
from .samples import SampleCatalog, SampleMedia

logger = logging.getLogger(__name__)

STATUS_QUEUED = "queued"
STATUS_PROCESSING = "processing"
STATUS_READY = "ready"
STATUS_FAILED = "failed"
STATUS_CANCELLED = "cancelled"

PIPELINES = {"depth-video-v1": ("vda-depth-v1", "dav2-depth-v1"), "splat-video-v1": ("sharp-splat-v1",)}
DEFAULT_PIPELINE = {"depth-video-v1": "vda-depth-v1", "splat-video-v1": "sharp-splat-v1"}

#: Original-video handoff: the worker returns the uploaded MP4 unchanged. This
#: is an explicitly labelled mock of the transport, never a model result.
MP4_FORMAT = "mp4-v1"
MP4_PASSTHROUGH = "mp4-passthrough-v1"
PIPELINES[MP4_FORMAT] = (MP4_PASSTHROUGH,)
DEFAULT_PIPELINE[MP4_FORMAT] = MP4_PASSTHROUGH

# Magic-byte signatures for common phone/camera containers.
_MP4_BRANDS = {
    b"isom", b"mp42", b"mp41", b"M4V ", b"MSNV", b"avc1",
    b"iso2", b"iso5", b"dash", b"qt  ",
}
_EBML = b"\x1a\x45\xdf\xa3"  # WebM / Matroska
_AVI = b"RIFF"

#: 8 characters from a 58-symbol alphabet: no look-alikes (0/O, 1/l/I) since
#: codes are meant to be read off a screen or typed by hand.
SHARE_CODE_LENGTH = 8
SHARE_ALPHABET = "".join(c for c in (string.ascii_letters + string.digits) if c not in "0O1lI")
SHARE_CODE_PATTERN = "^[%s]{%d}$" % (SHARE_ALPHABET, SHARE_CODE_LENGTH)


class UploadError(ValueError):
    """Upload was rejected; `status` is the HTTP error code to report."""

    def __init__(self, message: str, status: int = 400) -> None:
        super().__init__(message)
        self.status = status


class JobCapacityError(RuntimeError):
    """Too many in-flight jobs; the client should retry later."""


class ShareError(ValueError):
    """A share could not be created or found; `status` is the HTTP error code."""

    def __init__(self, message: str, status: int = 404) -> None:
        super().__init__(message)
        self.status = status


@dataclass(frozen=True)
class JobRecord:
    id: str
    format: str
    pipeline: str
    status: str
    progress: float
    city: str
    owner: str
    captured_at: Optional[str]
    client_id: Optional[str]
    sample_id: Optional[str]
    scene_id: Optional[str]
    seed_demo: int
    error: Optional[str]
    created_at: str
    updated_at: str
    ready_at: Optional[str]
    finished_at: Optional[str]
    #: Set while the clip is removed in the app; it is hidden until restored
    #: or purged. Appended last to match the columns' order in SELECT *.
    deleted_at: Optional[str] = None
    restore_deadline: Optional[str] = None
    #: Dispatcher bookkeeping; never part of the client contract.
    dispatched_at: Optional[float] = None
    next_attempt_at: Optional[float] = None
    attempts: int = 0
    dispatch_requested: int = 0
    dispatch_generation: int = 0
    dispatch_reservation_id: Optional[str] = None
    dispatch_claimed_generation: Optional[int] = None
    account_id: Optional[str] = None


@dataclass(frozen=True)
class ShareRecord:
    code: str
    job_id: str
    city: str
    caption: str
    created_at: str
    revoked_at: Optional[str]


def normalize_owner(value: Optional[str]) -> str:
    """Public owner handle: trimmed, bounded, no path-hostile characters."""
    owner = (value or "").strip()
    if not owner:
        return ""
    if len(owner) > 128:
        raise UploadError("owner must be at most 128 characters")
    allowed = set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.@ ")
    if not set(owner) <= allowed:
        raise UploadError("owner may only contain letters, digits, - _ . @ and spaces")
    return owner


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def isoformat(moment: datetime) -> str:
    return moment.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def parse_moment(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def parse_captured_at(value: Optional[str]) -> Optional[str]:
    """Validate an ISO8601 timestamp and normalize it to UTC."""
    if value is None or not value.strip():
        return None
    text = value.strip()
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    try:
        moment = datetime.fromisoformat(text)
    except ValueError as exc:
        raise UploadError(f"captured_at must be ISO8601, got {value!r}") from exc
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=timezone.utc)
    return isoformat(moment)


def looks_like_video(content_type: str, head: bytes) -> bool:
    # MP4/MOV files start with a size, "ftyp", then the brand.
    if len(head) >= 12 and head[4:8] == b"ftyp" and head[8:12] in _MP4_BRANDS:
        return True
    if head[4:8] == b"moov":
        return True
    if head.startswith(_EBML) or (head.startswith(_AVI) and head[8:12] == b"AVI "):
        return True
    return content_type.startswith("video/")


def _copy_limited(src: BinaryIO, dst: BinaryIO, limit: int) -> Tuple[int, str]:
    digest = hashlib.sha256()
    size = 0
    while True:
        chunk = src.read(1024 * 1024)
        if not chunk:
            break
        size += len(chunk)
        if size > limit:
            raise UploadError(f"video exceeds the {limit} byte upload limit", status=413)
        digest.update(chunk)
        dst.write(chunk)
    return size, digest.hexdigest()


class JobService:
    def __init__(self, settings: Settings, database: Database, samples: SampleCatalog) -> None:
        self.settings = settings
        self.db = database
        self.samples = samples
        self._submit_lock = threading.Lock()
        #: Archived jobs a restore is reviving, so a purge never deletes them.
        self._restoring: set[str] = set()

    # -- catalog ---------------------------------------------------------

    def catalog_scenes(self) -> list[Scene]:
        scenes = []
        for index, sample in enumerate(self.samples.all()):
            scenes.append(
                self._scene(
                    scene_id=f"sample-{sample.format}-{sample.sample_id}",
                    sample=sample,
                    city="Sample",
                    captured_at=isoformat(SampleCatalog.captured_at(index)),
                )
            )
        return scenes

    def _scene(
        self,
        *,
        scene_id: str,
        sample: SampleMedia,
        city: str,
        captured_at: str,
        owner: str = "",
    ) -> Scene:
        base = f"/media/{sample.format}/{sample.sample_id}"
        source = sample.source_file
        cover = sample.cover_file
        return Scene(
            id=scene_id,
            city=city,
            caption=sample.caption(),
            first_frame_description=sample.first_frame_description,
            captured_at=captured_at,
            is_mock=True,
            format=sample.format,
            manifest_url=f"{base}/{sample.manifest_file}",
            source_url=f"{base}/{source}" if source else f"{base}/{sample.manifest_file}",
            cover_url=f"{base}/{cover}" if cover else None,
            owner=owner,
        )

    # -- jobs ------------------------------------------------------------

    def submit(
        self,
        *,
        video: BinaryIO,
        filename: str,
        content_type: str,
        city: Optional[str],
        captured_at: Optional[str],
        client_id: Optional[str],
        format: str,
        owner: Optional[str] = None,
        pipeline: Optional[str] = None,
        access_principal: Optional[str] = None,
        account_id: Optional[str] = None,
    ) -> Tuple[Job, bool]:
        """Create a job. Returns (job, created); an idempotent replay returns created=False."""
        # Settings decide which formats this deployment accepts; the module
        # constant no longer lists every format once MP4 is enabled.
        if format not in self.settings.enabled_formats:
            raise UploadError(
                f"format must be one of {', '.join(self.settings.enabled_formats)}"
            )
        if format == MP4_FORMAT and not access_principal:
            raise UploadError("Sign in before submitting an original-video job", status=401)
        captured = parse_captured_at(captured_at)
        clean_city = (city or "").strip()
        if len(clean_city) > 120:
            raise UploadError("city must be at most 120 characters")
        client = (client_id or "").strip() or None
        if client is not None:
            try:
                uuid.UUID(client)
            except ValueError as exc:
                raise UploadError("client_id must be a UUID") from exc
        # The upload's owner defaults to its client id, so every device that
        # uploads is identified without an extra field.
        # Authenticated ownership is server-derived. A form/query owner is a
        # legacy guest compatibility field and is never an identity claim.
        owner_name = (account_id or normalize_owner(owner) or (client or ""))
        selected_pipeline = pipeline or DEFAULT_PIPELINE[format]
        if selected_pipeline not in PIPELINES[format]:
            raise UploadError("pipeline is not allowed for this format", status=422)

        with self._submit_lock:
            if client is not None:
                existing = self._by_client_id(client)
                if existing is not None:
                    if existing.deleted_at:
                        raise UploadError(
                            "client_id belongs to a removed clip; restore it in the app or use a new id",
                            status=409,
                        )
                    if existing.format != format or getattr(existing, "pipeline", selected_pipeline) != selected_pipeline:
                        raise UploadError(
                            "client_id was already used for a different format or pipeline", status=409
                        )
                    return self.to_job(existing), False

            if self._count_active() >= self.settings.max_jobs:
                raise JobCapacityError("too many active jobs; retry shortly")

            job_id = str(uuid.uuid4())
            now = utcnow()
            upload_path = self.settings.upload_dir / f"{job_id}.upload"
            temp_path = self.settings.upload_dir / f"{job_id}.part"
            try:
                with temp_path.open("wb") as dst:
                    size, sha = _copy_limited(video, dst, self.settings.max_upload_bytes)
                if size == 0:
                    raise UploadError("video is empty")
                with temp_path.open("rb") as src:
                    head = src.read(16)
                if not looks_like_video(content_type, head):
                    raise UploadError("video must be an MP4, WebM, MOV or similar video file")
                shutil.move(str(temp_path), str(upload_path))

                # Demo mode reuses the bundled samples so the app can show the
                # whole upload -> progress -> ready flow without a worker.
                simulate = self.settings.processing_mode == "mock" or self.settings.demo_seconds > 0
                previous = self._latest_sample(format) if simulate else None
                sample = self.samples.next_for(format, previous) if simulate else None
                with self.db.transaction() as connection:
                    connection.execute(
                        """
                        INSERT INTO jobs (id, format, pipeline, status, progress, city, owner, account_id, captured_at,
                                          client_id, sample_id, created_at, updated_at)
                        VALUES (?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            job_id,
                            format,
                            selected_pipeline,
                            STATUS_QUEUED,
                            clean_city,
                            owner_name,
                            account_id,
                            captured,
                            client,
                            sample.sample_id if sample else None,
                            isoformat(now),
                            isoformat(now),
                        ),
                    )
                    connection.execute(
                        """
                        INSERT INTO uploads (job_id, filename, content_type, size, sha256, path, created_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            job_id,
                            Path(filename or "upload.mp4").name[:255],
                            content_type or "application/octet-stream",
                            size,
                            sha,
                            str(upload_path),
                            isoformat(now),
                        ),
                    )
            except BaseException:
                temp_path.unlink(missing_ok=True)
                upload_path.unlink(missing_ok=True)
                raise
            return self.to_job(self._require(job_id)), True

    def get(self, job_id: str) -> Optional[Job]:
        record = self._find(job_id)
        if record is None or record.deleted_at:
            return None
        return self.to_job(record)

    def get_for_account(self, job_id: str, account_id: str) -> Optional[Job]:
        record = self._find(job_id)
        if record is None or record.deleted_at or record.account_id != account_id:
            return None
        return self.to_job(record)

    def account_jobs(self, account_id: str, statuses: Iterable[str] = ()) -> list[Job]:
        statuses = [status for status in statuses if status]
        sql = "SELECT * FROM jobs WHERE account_id=? AND seed_demo=0 AND deleted_at IS NULL"
        params: list = [account_id]
        if statuses:
            sql += f" AND status IN ({', '.join('?' for _ in statuses)})"
            params.extend(statuses)
        rows = self._rows(sql + " ORDER BY created_at DESC", params)
        return [self.to_job(JobRecord(**dict(row))) for row in rows]

    def account_scenes(self, account_id: str) -> list[Scene]:
        rows = self._rows(
            "SELECT * FROM jobs WHERE account_id=? AND status=? AND seed_demo=0 AND deleted_at IS NULL ORDER BY ready_at DESC, created_at DESC",
            (account_id, STATUS_READY),
        )
        return [scene for scene in (self.job_scene(JobRecord(**dict(row))) for row in rows) if scene is not None]

    def remove_for_account(self, job_id: str, account_id: str) -> None:
        record = self._find(job_id)
        if record is None or record.account_id != account_id or record.seed_demo:
            raise KeyError(job_id)
        self.remove(job_id, record.owner)

    def restore_for_account(self, job_id: str, account_id: str) -> Job:
        record = self._find(job_id)
        if record is None or record.account_id != account_id or record.seed_demo:
            raise KeyError(job_id)
        return self.restore(job_id, record.owner)

    def trash_for_account(self, account_id: str) -> list[tuple[Job, str, str, int]]:
        rows = self._rows("SELECT * FROM jobs WHERE account_id=? AND seed_demo=0 AND deleted_at IS NOT NULL ORDER BY deleted_at DESC", (account_id,))
        entries = []
        now = utcnow()
        for row in rows:
            record = JobRecord(**dict(row))
            deadline = record.restore_deadline or self.ARCHIVE_DEADLINE
            days_left = max(0, math.ceil((parse_moment(deadline) - now).total_seconds() / 86400))
            entries.append((self.to_job(replace(record, deleted_at=None)), record.deleted_at, deadline, days_left))
        return entries

    def scene_for_account(self, scene_id: str, account_id: str) -> Optional[Scene]:
        rows = self._rows("SELECT * FROM jobs WHERE scene_id=? AND account_id=? AND deleted_at IS NULL", (scene_id, account_id))
        return self.job_scene(JobRecord(**dict(rows[0]))) if rows else None

    def owner_jobs(
        self, owner: str, statuses: Iterable[str]
    ) -> list[Job]:
        """Jobs uploaded by one owner, newest first, limited to `statuses`.

        Only real uploads count: seeded demo travelers are not this device's
        work even if a handle matches. An empty `statuses` lists every job.
        """
        owner = normalize_owner(owner)
        statuses = [status for status in statuses if status]
        if not owner:
            return []
        sql = "SELECT * FROM jobs WHERE owner = ? AND seed_demo = 0"
        sql += " AND deleted_at IS NULL"
        params: list = [owner]
        if statuses:
            sql += f" AND status IN ({', '.join('?' for _ in statuses)})"
            params.extend(statuses)
        rows = self._rows(sql + " ORDER BY created_at DESC", params)
        return [self.to_job(JobRecord(**dict(row))) for row in rows]

    def retry(self, job_id: str) -> Job:
        """Requeue this job, the same row and the same upload.

        A failed job may still hold its worker lease (the worker gave up on
        its own, or the lease has not expired yet). Leaving it would block
        the dispatcher, which refuses to reserve a job with a live lease, so
        a retried job would sit in the queue looking healthy but never run.
        The dispatcher's attempt counter is reset for the same reason: a
        deliberate retry is a fresh start, not the tail of the old budget.
        """
        record = self._require(job_id)
        if record.deleted_at:
            raise UploadError("This clip was removed", status=409)
        if record.status in (STATUS_QUEUED, STATUS_PROCESSING):
            # Already on its way: retrying twice must not reset a running job.
            return self.to_job(record)
        if record.status not in (STATUS_FAILED, STATUS_CANCELLED):
            raise UploadError("only failed or cancelled jobs can be retried", status=409)
        now = isoformat(utcnow())
        with self.db.transaction() as connection:
            current = connection.execute(
                "SELECT status FROM jobs WHERE id = ?", (job_id,)
            ).fetchone()
            if current is None or current["status"] not in (STATUS_FAILED, STATUS_CANCELLED):
                # A worker finished it between our read and the write.
                return self.to_job(self._require(job_id))
            connection.execute(
                """
                UPDATE jobs SET status = ?, progress = 0, error = NULL,
                                ready_at = NULL, finished_at = NULL, updated_at = ?,
                                dispatched_at = NULL, next_attempt_at = NULL, attempts = 0
                WHERE id = ?
                """,
                (STATUS_QUEUED, now, job_id),
            )
            # The old worker must not publish a result into the requeued job.
            connection.execute("DELETE FROM worker_leases WHERE job_id = ?", (job_id,))
        return self.to_job(self._require(job_id))

    def cancel(self, job_id: str) -> Job:
        """Stop a queued or processing job; cancelling twice is harmless.

        The upload is kept: a cancelled job may be inspected or retried later,
        and retention (§ cleanup) removes it with the job. Any worker lease is
        released so the worker's next heartbeat or result gets a 409.
        """
        record = self._require(job_id)
        if record.deleted_at:
            raise UploadError("This clip was removed", status=409)
        if record.status in (STATUS_CANCELLED,):
            return self.to_job(record)
        if record.status not in (STATUS_QUEUED, STATUS_PROCESSING):
            raise UploadError("only queued or processing jobs can be cancelled", status=409)
        now = isoformat(utcnow())
        with self.db.transaction() as connection:
            current = connection.execute(
                "SELECT status FROM jobs WHERE id = ?", (job_id,)
            ).fetchone()
            if current is None or current["status"] not in (STATUS_QUEUED, STATUS_PROCESSING):
                # A worker finished it between our read and the write.
                return self.to_job(self._require(job_id))
            connection.execute(
                """
                UPDATE jobs SET status = ?, error = NULL, ready_at = NULL,
                                finished_at = ?, updated_at = ?
                WHERE id = ?
                """,
                (STATUS_CANCELLED, now, now, job_id),
            )
            connection.execute("DELETE FROM worker_leases WHERE job_id = ?", (job_id,))
        return self.to_job(self._require(job_id))

    def tick(self) -> None:
        """Advance simulated processing for the jobs that are due.

        Demo seconds override external mode on purpose: that is an explicit,
        labelled demonstration, not real processing.
        """
        demo = self.settings.demo_seconds > 0
        if self.settings.processing_mode == "external" and not demo:
            # A lost worker should surface an actionable retry, not a silent
            # spin. This only fails a job whose worker lease actually expired;
            # the dispatcher's recovery decides first whether it is retried
            # under its attempt bound, and a retried job (lease, reservation
            # and counter reset) is left alone. The expired lease is released
            # so no row outlives the job that owned it.
            now = utcnow()
            with self.db.transaction() as con:
                expired = con.execute(
                    "SELECT job_id FROM worker_leases WHERE expires_at <= ?",
                    (now.timestamp(),),
                ).fetchall()
                ids = [row["job_id"] for row in expired]
                for job_id in ids:
                    con.execute(
                        """UPDATE jobs SET status='failed',
                           error='The worker disconnected. Retry this video.',
                           updated_at=?, finished_at=? WHERE id=? AND status='processing'""",
                        (isoformat(now), isoformat(now), job_id),
                    )
                    con.execute("DELETE FROM worker_leases WHERE job_id=?", (job_id,))
            return
        now = utcnow()
        with self.db.transaction() as connection:
            rows = connection.execute(
                "SELECT * FROM jobs WHERE status IN (?, ?) ORDER BY created_at",
                (STATUS_QUEUED, STATUS_PROCESSING),
            ).fetchall()
            for row in rows:
                record = JobRecord(**dict(row))
                elapsed = max(0.0, (now - parse_moment(record.created_at)).total_seconds())
                total = max(
                    0.05,
                    self.settings.demo_seconds if demo else self.settings.processing_seconds,
                )
                progress = min(1.0, elapsed / total)
                if progress >= 1.0:
                    # A demo job is only ready once its sample scene resolves;
                    # otherwise the app would stop polling on a ready job with
                    # nothing to show. Retry on the next tick instead.
                    scene_id = f"job-{record.id}"
                    scene_ready = record.sample_id and self.samples.get(
                        record.format, record.sample_id
                    )
                    if scene_ready:
                        connection.execute(
                            """
                            UPDATE jobs SET status = ?, progress = 1, scene_id = ?,
                                            ready_at = ?, finished_at = ?, updated_at = ?
                            WHERE id = ?
                            """,
                            (
                                STATUS_READY,
                                scene_id,
                                isoformat(now),
                                isoformat(now),
                                isoformat(now),
                                record.id,
                            ),
                        )
                    else:
                        logger.warning(
                            "Job %s has no sample scene for %s/%s; staying processing",
                            record.id,
                            record.format,
                            record.sample_id,
                        )
                        connection.execute(
                            "UPDATE jobs SET status = ?, progress = ?, updated_at = ? WHERE id = ?",
                            (STATUS_PROCESSING, round(progress, 4), isoformat(now), record.id),
                        )
                else:
                    connection.execute(
                        "UPDATE jobs SET status = ?, progress = ?, updated_at = ? WHERE id = ?",
                        (STATUS_PROCESSING, round(progress, 4), isoformat(now), record.id),
                    )

    def all_scenes(self) -> list[Scene]:
        """Demo catalog plus one scene per ready job (newest job first)."""
        scenes = self.catalog_scenes()
        rows = self._rows(
            "SELECT * FROM jobs WHERE status = ? AND deleted_at IS NULL AND account_id IS NULL "
            "ORDER BY ready_at DESC, created_at DESC",
            (STATUS_READY,),
        )
        for row in rows:
            scene = self.job_scene(JobRecord(**dict(row)))
            if scene is not None:
                scenes.append(scene)
        return scenes

    def scene_by_id(self, scene_id: str) -> Optional[Scene]:
        rows = self._rows(
            "SELECT * FROM jobs WHERE scene_id = ? AND deleted_at IS NULL", (scene_id,)
        )
        if not rows:
            return None
        return self.job_scene(JobRecord(**dict(rows[0])))

    def owner_scenes(self, owner: str) -> list[Scene]:
        """Every ready scene made by one owner, newest first."""
        owner = normalize_owner(owner)
        if not owner:
            return []
        rows = self._rows(
            "SELECT * FROM jobs WHERE status = ? AND owner = ? AND seed_demo = 0 "
            "AND deleted_at IS NULL "
            "ORDER BY ready_at DESC, created_at DESC",
            (STATUS_READY, owner),
        )
        return [
            scene
            for scene in (self.job_scene(JobRecord(**dict(row))) for row in rows)
            if scene is not None
        ]

    def feed(self, cursor: Optional[str], limit: int) -> tuple[list[Scene], Optional[str]]:
        """Recommended scenes from everyone, newest first, keyset-paginated.

        The demo catalog leads the first page so an empty server still has
        something to show; after it come the seeded demo travelers and every
        finished upload.
        """
        offset = 0
        if cursor:
            try:
                offset = int(cursor)
            except ValueError as exc:
                raise UploadError("cursor must be a value returned by the feed") from exc
            if offset < 0:
                raise UploadError("cursor must be a value returned by the feed")

        seeded = []
        rows = self._rows(
            "SELECT * FROM jobs WHERE status = ? AND seed_demo = 1 AND deleted_at IS NULL "
            "ORDER BY ready_at DESC, created_at DESC",
            (STATUS_READY,),
        )
        for row in rows:
            scene = self.job_scene(JobRecord(**dict(row)))
            if scene is not None:
                seeded.append(scene)

        uploaded = []
        rows = self._rows(
            "SELECT * FROM jobs WHERE status = ? AND seed_demo = 0 AND account_id IS NULL AND deleted_at IS NULL "
            "ORDER BY ready_at DESC, created_at DESC",
            (STATUS_READY,),
        )
        for row in rows:
            scene = self.job_scene(JobRecord(**dict(row)))
            if scene is not None:
                uploaded.append(scene)

        # The pool must not change shape between pages, or the cursor would
        # point at a different scene. The demo catalog always leads it.
        pool = self.catalog_scenes() + seeded + uploaded
        page = pool[offset : offset + limit]
        consumed = offset + len(page)
        next_cursor = str(consumed) if consumed < len(pool) else None
        return page, next_cursor

    # -- shares ----------------------------------------------------------

    def share_url(self, code: str) -> str:
        return f"{self.settings.share_base_url}/{code}"

    def create_share(
        self,
        job_id: str,
        *,
        city: Optional[str] = None,
        caption: Optional[str] = None,
    ) -> Share:
        """Publish a ready scene at a short link. Re-sharing a job keeps its code."""
        record = self._find(job_id)
        if record is None or record.deleted_at:
            raise ShareError("Job not found", status=404)
        if record.status != STATUS_READY or not self.job_scene(record):
            raise ShareError("The clip is not ready to share yet", status=409)
        clean_city = (city if city is not None else record.city).strip()[:120]
        scene = self.job_scene(record)
        assert scene is not None
        clean_caption = (caption if caption is not None else scene.caption).strip()[:300]

        existing = self._rows("SELECT * FROM shares WHERE job_id = ?", (job_id,))
        if existing and not existing[0]["revoked_at"]:
            share = ShareRecord(**dict(existing[0]))
        else:
            now = isoformat(utcnow())
            with self.db.transaction() as connection:
                if existing:
                    connection.execute(
                        "UPDATE shares SET city = ?, caption = ?, revoked_at = NULL WHERE job_id = ?",
                        (clean_city, clean_caption, job_id),
                    )
                    code = existing[0]["code"]
                else:
                    code = self._new_share_code(connection)
                    connection.execute(
                        """
                        INSERT INTO shares (code, job_id, city, caption, created_at)
                        VALUES (?, ?, ?, ?, ?)
                        """,
                        (code, job_id, clean_city, clean_caption, now),
                    )
            share = ShareRecord(
                code=code,
                job_id=job_id,
                city=clean_city,
                caption=clean_caption,
                created_at=now,
                revoked_at=None,
            )
        return Share(
            code=share.code,
            url=self.share_url(share.code),
            scene=scene,
            created_at=share.created_at,
        )

    def share(self, code: str) -> Optional[Share]:
        """The live share for a code, or None if it is unknown or revoked."""
        rows = self._rows(
            "SELECT * FROM shares WHERE code = ? AND revoked_at IS NULL", (code,)
        )
        if not rows:
            return None
        record = ShareRecord(**dict(rows[0]))
        job = self._find(record.job_id)
        scene = self.job_scene(job) if job and not job.deleted_at else None
        if scene is None:
            return None
        return Share(
            code=record.code,
            url=self.share_url(record.code),
            scene=scene,
            created_at=record.created_at,
        )

    def revoke_share(self, code: str) -> bool:
        with self.db.transaction() as connection:
            cursor = connection.execute(
                "UPDATE shares SET revoked_at = ? WHERE code = ? AND revoked_at IS NULL",
                (isoformat(utcnow()), code),
            )
            return cursor.rowcount > 0

    # -- archiving (trash) -------------------------------------------------
    # An archived clip is hidden from every listing and share page but kept on
    # disk, so it can be restored from the app's settings. It is never purged
    # on a timer: only deleting its account removes it for good. The wire
    # fields keep their historical names (`deleted_at`, `restore_deadline`,
    # `days_left`) so installed app builds keep decoding them; the response
    # contract marks them as archive metadata.

    #: Restore deadline reported for an archived clip. It lies far beyond any
    #: purge check, so an archive never expires while its account exists.
    ARCHIVE_DEADLINE = "9999-12-31T23:59:59+00:00"

    def remove(self, job_id: str, owner: str) -> None:
        """Archive one of `owner`'s clips; archiving it again is harmless."""
        owner_name = normalize_owner(owner)
        if not owner_name:
            raise UploadError("owner is required")
        record = self._find(job_id)
        if record is None or record.owner != owner_name or record.seed_demo:
            raise KeyError(job_id)
        if record.deleted_at:
            return
        now = utcnow()
        with self.db.transaction() as connection:
            connection.execute(
                """
                UPDATE jobs SET deleted_at = ?, restore_deadline = ?, updated_at = ?
                WHERE id = ? AND deleted_at IS NULL
                """,
                (isoformat(now), self.ARCHIVE_DEADLINE, isoformat(now), job_id),
            )
            # Nothing is archived that is still running: the app's archive
            # stops preparation exactly like a cancel, and the clip enters the
            # archive from there.
            connection.execute(
                """
                UPDATE jobs SET status = ?, progress = 0, finished_at = ?, updated_at = ?
                WHERE id = ? AND status IN (?, ?)
                """,
                (STATUS_CANCELLED, isoformat(now), isoformat(now), job_id,
                 STATUS_QUEUED, STATUS_PROCESSING),
            )
            # A live stream must not keep serving an archived clip, and a worker
            # must not keep processing it.
            connection.execute("DELETE FROM worker_leases WHERE job_id = ?", (job_id,))

    def restore(self, job_id: str, owner: str) -> Job:
        """Bring an archived clip back; restoring a kept clip is harmless."""
        owner_name = normalize_owner(owner)
        if not owner_name:
            raise UploadError("owner is required")
        record = self._find(job_id)
        if record is None or record.owner != owner_name or record.seed_demo:
            raise KeyError(job_id)
        if not record.deleted_at:
            return self.to_job(record)
        # Only archives written before the archive became permanent carry a
        # real deadline. Marking the restore first keeps the next purge from
        # deleting the row while it is being revived.
        self._restoring.add(job_id)
        try:
            with self.db.transaction() as connection:
                connection.execute(
                    "UPDATE jobs SET deleted_at = NULL, restore_deadline = NULL, updated_at = ? WHERE id = ?",
                    (isoformat(utcnow()), job_id),
                )
        finally:
            self._restoring.discard(job_id)
        return self.to_job(self._require(job_id))

    def trash(self, owner: str) -> list[tuple[Job, str, str, int]]:
        """Archived clips of one owner, newest archive first, with their metadata."""
        owner_name = normalize_owner(owner)
        if not owner_name:
            return []
        now = utcnow()
        rows = self._rows(
            "SELECT * FROM jobs WHERE owner = ? AND seed_demo = 0 AND deleted_at IS NOT NULL "
            "ORDER BY deleted_at DESC",
            (owner_name,),
        )
        entries = []
        for row in rows:
            record = JobRecord(**dict(row))
            if not record.deleted_at:
                continue
            deadline = record.restore_deadline or self.ARCHIVE_DEADLINE
            remaining = parse_moment(deadline) - now
            days_left = max(0, math.ceil(remaining.total_seconds() / 86400))
            # The entry keeps the scene it had, so the app can show its cover
            # and city while it is archived.
            entries.append((self.to_job(replace(record, deleted_at=None)), record.deleted_at, deadline, days_left))
        return entries

    def purge_trash(self) -> int:
        """Permanently delete archived clips past their restore deadline.

        New archives never carry a real deadline, so this only clears rows
        written by the old 30-day trash; account deletion is what removes
        archived clips now.
        """
        now = isoformat(utcnow())
        with self.db.transaction() as connection:
            rows = connection.execute(
                "SELECT id FROM jobs WHERE deleted_at IS NOT NULL "
                "AND restore_deadline IS NOT NULL AND restore_deadline <= ?",
                (now,),
            ).fetchall()
        removed = 0
        for row in rows:
            if row["id"] in self._restoring:
                continue
            self._purge(row["id"])
            removed += 1
        return removed

    def _purge(self, job_id: str) -> bool:
        """Delete one job, its upload, its result files and its shares."""
        upload = self._rows("SELECT path FROM uploads WHERE job_id = ?", (job_id,))
        for row in upload:
            Path(row["path"]).unlink(missing_ok=True)
        shutil.rmtree(self.settings.result_dir / job_id, ignore_errors=True)
        with self.db.transaction() as connection:
            current = connection.execute(
                "SELECT deleted_at FROM jobs WHERE id = ?", (job_id,)
            ).fetchone()
            # Only an archived job is purged here; a concurrent restore wins.
            if current is None or not current["deleted_at"]:
                return False
            connection.execute("DELETE FROM uploads WHERE job_id = ?", (job_id,))
            connection.execute("DELETE FROM worker_leases WHERE job_id = ?", (job_id,))
            connection.execute("DELETE FROM worker_results WHERE job_id = ?", (job_id,))
            connection.execute("DELETE FROM shares WHERE job_id = ?", (job_id,))
            connection.execute("DELETE FROM jobs WHERE id = ?", (job_id,))
        return True

    def job_scene(self, record: JobRecord) -> Optional[Scene]:
        # A removed clip is hidden at once, whatever its status: this must come
        # before the ready branch or a deleted worker result stays reachable.
        if record.deleted_at:
            return None
        results = self._rows("SELECT * FROM worker_results WHERE job_id = ?", (record.id,))
        if record.status == STATUS_READY and record.scene_id and results:
            result = results[0]
            base = f"/results/{record.id}"
            # The MP4 passthrough returns the upload unchanged; the app must
            # present it as a mock, never as a model result.
            passthrough = record.format == MP4_FORMAT
            return Scene(id=record.scene_id, city=record.city, caption="Processed memory",
                         first_frame_description=describe(
                             self.settings.result_dir / record.id / result["source_file"]),
                         captured_at=record.captured_at or record.ready_at or record.created_at,
                         is_mock=passthrough, format=record.format,
                         manifest_url=f"{base}/{result['manifest_file']}",
                         source_url=f"{base}/{result['source_file']}", owner=record.owner)
        # Seeded demo travelers reuse bundled samples, so they render in both
        # mock and external mode.
        if record.seed_demo and record.status == STATUS_READY and record.sample_id:
            sample = self.samples.get(record.format, record.sample_id)
            if sample is not None:
                return self._scene(
                    scene_id=record.scene_id or f"seed-{record.sample_id}",
                    sample=sample,
                    city=record.city or "Sample",
                    captured_at=record.captured_at or record.ready_at or record.created_at,
                    owner=record.owner,
                )
        if self.settings.processing_mode == "external" and self.settings.demo_seconds <= 0:
            return None
        if record.status != STATUS_READY or not record.scene_id or not record.sample_id:
            return None
        sample = self.samples.get(record.format, record.sample_id)
        if sample is None:
            logger.warning("Job %s references unknown sample %s", record.id, record.sample_id)
            return None
        return self._scene(
            scene_id=record.scene_id,
            sample=sample,
            city=record.city or "Sample",
            captured_at=record.captured_at or record.ready_at or record.created_at,
            owner=record.owner,
        )

    def to_job(self, record: JobRecord) -> Job:
        scene = self.job_scene(record)
        status = record.status
        if status == STATUS_READY and scene is None:
            # A ready job the app cannot open is a dead end: the client stops
            # polling on ready and has nothing to install. Report it as failed
            # with an actionable error (e.g. a demo job whose sample is gone).
            status = STATUS_FAILED
            scene = None
            error = record.error or "the processed clip is unavailable"
        else:
            error = record.error
        return Job(
            id=record.id,
            pipeline=record.pipeline,
            research_only=record.pipeline == "sharp-splat-v1",
            status=status,
            progress=record.progress,
            scene=scene,
            error=error,
        )

    def cleanup(self) -> int:
        """Drop expired finished jobs and their uploads.

        Archived clips are skipped: they live until their account is deleted,
        not until the job-retention cutoff.
        """
        try:
            self.purge_trash()
        except sqlite3.Error:
            logger.exception("Trash purge failed")
        if self.settings.job_retention_days <= 0:
            return 0
        cutoff = isoformat(utcnow() - timedelta(days=self.settings.job_retention_days))
        removed = 0
        with self.db.transaction() as connection:
            rows = connection.execute(
                "SELECT id FROM jobs WHERE finished_at IS NOT NULL AND finished_at < ? "
                "AND deleted_at IS NULL AND restore_deadline IS NULL",
                (cutoff,),
            ).fetchall()
            for row in rows:
                upload = connection.execute(
                    "SELECT path FROM uploads WHERE job_id = ?", (row["id"],)
                ).fetchone()
                if upload:
                    Path(upload["path"]).unlink(missing_ok=True)
                shutil.rmtree(self.settings.result_dir / row["id"], ignore_errors=True)
                connection.execute("DELETE FROM uploads WHERE job_id = ?", (row["id"],))
                connection.execute("DELETE FROM worker_leases WHERE job_id = ?", (row["id"],))
                connection.execute("DELETE FROM worker_results WHERE job_id = ?", (row["id"],))
                connection.execute("DELETE FROM shares WHERE job_id = ?", (row["id"],))
                connection.execute("DELETE FROM jobs WHERE id = ?", (row["id"],))
                removed += 1
        return removed

    # -- helpers ---------------------------------------------------------

    def _rows(self, sql: str, params: Iterable = ()) -> list[sqlite3.Row]:
        with self.db.read() as connection:
            return connection.execute(sql, tuple(params)).fetchall()

    def demo_travelers_present(self) -> bool:
        """True once the demo travelers have been written to the database."""
        rows = self._rows("SELECT 1 FROM jobs WHERE seed_demo = 1 LIMIT 1")
        return bool(rows)

    def add_demo_scene(
        self,
        *,
        owner: str,
        city: str,
        format: str,
        sample_id: str,
        captured_at: str,
        ready_at: str,
    ) -> bool:
        """Store one seeded demo post. Returns False if it already exists.

        Seeded rows are ordinary ready jobs, so the feed, scene lookup and
        media routes serve them unchanged; they are only marked so they never
        count as a person's own upload.
        """
        owner_name = normalize_owner(owner)
        if not owner_name:
            raise UploadError("the demo traveler needs a handle")
        if self.samples.get(format, sample_id) is None:
            raise UploadError(f"unknown sample {format}/{sample_id}")
        job_id = f"seed-{format}-{sample_id}-{owner_name}".replace(" ", "-")
        with self.db.transaction() as connection:
            existing = connection.execute(
                "SELECT 1 FROM jobs WHERE id = ?", (job_id,)
            ).fetchone()
            if existing is not None:
                return False
            connection.execute(
                """
                INSERT INTO jobs (id, format, pipeline, status, progress, city, owner,
                                  captured_at, sample_id, scene_id, seed_demo,
                                  created_at, updated_at, ready_at, finished_at)
                VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?, ?, 1, ?, ?, ?, ?)
                """,
                (
                    job_id,
                    format,
                    DEFAULT_PIPELINE[format],
                    STATUS_READY,
                    city,
                    owner_name,
                    captured_at,
                    sample_id,
                    f"seed-{sample_id}-{owner_name}".replace(" ", "-"),
                    ready_at,
                    ready_at,
                    ready_at,
                    ready_at,
                ),
            )
        return True

    def _find(self, job_id: str) -> Optional[JobRecord]:
        rows = self._rows("SELECT * FROM jobs WHERE id = ?", (job_id,))
        return JobRecord(**dict(rows[0])) if rows else None

    def _require(self, job_id: str) -> JobRecord:
        record = self._find(job_id)
        if record is None:
            raise KeyError(job_id)
        return record

    def _by_client_id(self, client_id: str) -> Optional[JobRecord]:
        rows = self._rows("SELECT * FROM jobs WHERE client_id = ?", (client_id,))
        return JobRecord(**dict(rows[0])) if rows else None

    def _latest_sample(self, format: str) -> Optional[SampleMedia]:
        rows = self._rows(
            "SELECT sample_id FROM jobs WHERE format = ? AND sample_id IS NOT NULL "
            "ORDER BY created_at DESC LIMIT 1",
            (format,),
        )
        return self.samples.get(format, rows[0]["sample_id"]) if rows else None

    def _count_active(self) -> int:
        rows = self._rows(
            "SELECT COUNT(*) AS n FROM jobs WHERE status IN (?, ?)",
            (STATUS_QUEUED, STATUS_PROCESSING),
        )
        return int(rows[0]["n"])

    @staticmethod
    def _new_share_code(connection: sqlite3.Connection) -> str:
        for _ in range(20):
            code = "".join(secrets.choice(SHARE_ALPHABET) for _ in range(SHARE_CODE_LENGTH))
            taken = connection.execute(
                "SELECT 1 FROM shares WHERE code = ?", (code,)
            ).fetchone()
            if taken is None:
                return code
        raise ShareError("Could not allocate a share code; retry", status=503)
