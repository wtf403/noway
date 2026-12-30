"""Runtime configuration for the Noway mock backend."""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path
from typing import Mapping, Optional

BACKEND_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_MEDIA_ROOT = BACKEND_ROOT / "media"
DEFAULT_STATE_DIR = BACKEND_ROOT / "state"
DEFAULT_UPLOAD_DIR = DEFAULT_STATE_DIR / "uploads"
DEFAULT_DB_PATH = DEFAULT_STATE_DIR / "noway.sqlite3"

#: Cap on a single uploaded clip. Real 5 second clips are a few MB.
DEFAULT_MAX_UPLOAD_BYTES = 512 * 1024 * 1024

#: How long a job stays "processing" before turning "ready".
DEFAULT_PROCESSING_SECONDS = 3.0

#: Demo only: when set, every upload advances through queued/processing and
#: turns ready after this many seconds with a bundled sample output, even in
#: external mode where a real worker would normally be required. 0 disables it.
DEFAULT_DEMO_SECONDS = 0.0

#: Finished jobs (and their uploads) are pruned after this many days.
DEFAULT_JOB_RETENTION_DAYS = 7

#: Legacy trash retention. Archived clips no longer expire: they are kept
#: until their account is deleted. The value still bounds the purge of
#: archives written by older backends that carried a real deadline.
DEFAULT_TRASH_RETENTION_DAYS = 30

#: Guard against a client flooding POST /v1/jobs.
DEFAULT_MAX_JOBS = 200

#: Public origin used to build share links (https://noway.video/<code>).
DEFAULT_SHARE_BASE_URL = "https://noway.video"

#: Where the static www/ landing page lives (opened when noway.video/ is hit).
DEFAULT_WEB_ROOT = BACKEND_ROOT.parent / "www"

SPLAT_FORMAT = "splat-video-v1"
DEPTH_FORMAT = "depth-video-v1"
#: Original-video handoff. It is not part of the always-supported spatial
#: formats: it is enabled only by an explicit capture setting, so nothing is
#: advertised (or claimable) until a worker for it is deployed.
MP4_FORMAT = "mp4-v1"
MP4_PASSTHROUGH = "mp4-passthrough-v1"
SUPPORTED_FORMATS = (SPLAT_FORMAT, DEPTH_FORMAT)


@dataclass(frozen=True)
class Settings:
    media_root: Path = DEFAULT_MEDIA_ROOT
    state_dir: Path = DEFAULT_STATE_DIR
    db_path: Path = DEFAULT_DB_PATH
    upload_dir: Path = DEFAULT_UPLOAD_DIR
    max_upload_bytes: int = DEFAULT_MAX_UPLOAD_BYTES
    processing_seconds: float = DEFAULT_PROCESSING_SECONDS
    demo_seconds: float = DEFAULT_DEMO_SECONDS
    job_retention_days: int = DEFAULT_JOB_RETENTION_DAYS
    trash_retention_days: int = DEFAULT_TRASH_RETENTION_DAYS
    max_jobs: int = DEFAULT_MAX_JOBS
    share_base_url: str = DEFAULT_SHARE_BASE_URL
    web_root: Path = DEFAULT_WEB_ROOT

    processing_mode: str = "mock"
    worker_token: str = field(default="", repr=False)
    admin_token: str = field(default="", repr=False)
    admin_cookie_secure: bool = False
    apple_audience: str = "com.wtf403.noway"
    apple_issuer: str = "https://appleid.apple.com"
    apple_jwks_url: str = "https://appleid.apple.com/auth/keys"
    apple_client_id: str = "com.wtf403.noway"
    apple_team_id: str = ""
    apple_key_id: str = ""
    apple_private_key_file: Optional[Path] = None
    apple_client_secret: str = field(default="", repr=False)
    apple_vault_key_file: Optional[Path] = None
    apple_vault_key: str = field(default="", repr=False)
    session_seconds: int = 60 * 60 * 24 * 30
    #: Dispatcher is a separate controller process and never launches by default.
    dispatch_command: str = ""
    dispatch_max_concurrent: int = 1
    dispatch_max_attempts: int = 2
    lease_seconds: int = 900
    max_result_bytes: int = 2 * 1024 * 1024 * 1024
    max_result_files: int = 10000
    validation_timeout: int = 120
    cors_origins: tuple[str, ...] = ("http://127.0.0.1:8766", "http://localhost:8766")

    #: What the app should capture with. Empty means "not advertised": the
    #: app keeps its historical default. Only set this once a worker that can
    #: actually process that format is deployed, so a phone never uploads a
    #: format nothing will claim.
    capture_pipeline: str = ""
    maintenance_hold: bool = False

    @property
    def enabled_formats(self) -> tuple[str, ...]:
        """Formats this deployment accepts; MP4 only with explicit capture."""
        if self.capture_pipeline == MP4_PASSTHROUGH:
            return (*SUPPORTED_FORMATS, MP4_FORMAT)
        return SUPPORTED_FORMATS

    @property
    def result_dir(self) -> Path:
        return self.state_dir / "results"

    def __post_init__(self) -> None:
        if type(self.maintenance_hold) is not bool:
            raise ValueError("maintenance_hold must be boolean")
        if self.processing_mode not in ("mock", "external"):
            raise ValueError("NOWAY_PROCESSING_MODE must be mock or external")
        if self.processing_mode == "external" and len(self.worker_token) < 32:
            raise ValueError("external mode requires NOWAY_WORKER_TOKEN of at least 32 characters")
        if self.lease_seconds < 1 or self.max_result_bytes < 1 or self.max_result_files < 1 or self.validation_timeout < 1:
            raise ValueError("Worker limits must be positive")
        if self.demo_seconds < 0:
            raise ValueError("NOWAY_DEMO_SECONDS must not be negative")
        if self.capture_pipeline:
            # Imported here, not at module load: service imports this module.
            from .service import PIPELINES

            known = {p for pipelines in PIPELINES.values() for p in pipelines}
            if self.capture_pipeline not in known:
                raise ValueError("capture_pipeline must be a known pipeline")
            if self.capture_pipeline == MP4_PASSTHROUGH and (
                    self.processing_mode != "external" or self.demo_seconds):
                raise ValueError("MP4 passthrough requires external non-demo processing")
        if not (1 <= self.dispatch_max_concurrent <= 4 and 1 <= self.dispatch_max_attempts <= 5):
            raise ValueError("Dispatcher limits must be within 1..4 concurrent and 1..5 attempts")
        if self.dispatch_command and self.processing_mode != "external":
            raise ValueError("NOWAY_DISPATCH_COMMAND requires external processing mode")

    @classmethod
    def from_env(cls, env: Optional[Mapping[str, str]] = None) -> "Settings":
        env = os.environ if env is None else env
        defaults = cls()

        def path(name: str, default: Path) -> Path:
            raw = env.get(name)
            return Path(raw).expanduser().resolve() if raw else default

        def number(name: str, default, cast):
            raw = env.get(name)
            try:
                return cast(raw) if raw not in (None, "") else default
            except ValueError as exc:
                raise ValueError(f"Invalid value for {name}: {raw!r}") from exc

        hold = env.get("NOWAY_MAINTENANCE_HOLD", "0")
        if hold not in ("0", "1"):
            raise ValueError("NOWAY_MAINTENANCE_HOLD must be 0 or 1")
        state_dir = path("NOWAY_STATE_DIR", defaults.state_dir)
        return cls(
            processing_mode=env.get("NOWAY_PROCESSING_MODE", "mock"),
            maintenance_hold=hold == "1",
            capture_pipeline=env.get("NOWAY_CAPTURE_PIPELINE", ""),
            worker_token=env.get("NOWAY_WORKER_TOKEN", ""),
            admin_token=env.get("NOWAY_ADMIN_TOKEN", ""),
            admin_cookie_secure=env.get("NOWAY_ADMIN_COOKIE_SECURE", "0") == "1",
            apple_audience=env.get("NOWAY_APPLE_AUDIENCE", defaults.apple_audience),
            apple_issuer=env.get("NOWAY_APPLE_ISSUER", defaults.apple_issuer),
            apple_jwks_url=env.get("NOWAY_APPLE_JWKS_URL", defaults.apple_jwks_url),
            apple_client_id=env.get("NOWAY_APPLE_CLIENT_ID", env.get("NOWAY_APPLE_AUDIENCE", defaults.apple_client_id)),
            apple_team_id=env.get("NOWAY_APPLE_TEAM_ID", ""),
            apple_key_id=env.get("NOWAY_APPLE_KEY_ID", ""),
            apple_private_key_file=path("NOWAY_APPLE_PRIVATE_KEY_FILE", Path("")) if env.get("NOWAY_APPLE_PRIVATE_KEY_FILE") else None,
            apple_client_secret=env.get("NOWAY_APPLE_CLIENT_SECRET", ""),
            apple_vault_key_file=path("NOWAY_APPLE_VAULT_KEY_FILE", Path("")) if env.get("NOWAY_APPLE_VAULT_KEY_FILE") else None,
            apple_vault_key=env.get("NOWAY_APPLE_VAULT_KEY", ""),
            session_seconds=number("NOWAY_SESSION_SECONDS", defaults.session_seconds, int),
            dispatch_command=env.get("NOWAY_DISPATCH_COMMAND", ""),
            dispatch_max_concurrent=number("NOWAY_DISPATCH_MAX_CONCURRENT", 1, int),
            dispatch_max_attempts=number("NOWAY_DISPATCH_MAX_ATTEMPTS", 2, int),
            lease_seconds=number("NOWAY_LEASE_SECONDS", 900, int),
            max_result_bytes=number("NOWAY_MAX_RESULT_BYTES", 2 * 1024 * 1024 * 1024, int),
            validation_timeout=number("NOWAY_VALIDATION_TIMEOUT", 120, int),
            cors_origins=tuple(v.strip() for v in env.get("NOWAY_CORS_ORIGINS", "http://127.0.0.1:8766,http://localhost:8766").split(",") if v.strip()),
            max_result_files=number("NOWAY_MAX_RESULT_FILES", 10000, int),
            media_root=path("NOWAY_MEDIA_ROOT", defaults.media_root),
            state_dir=state_dir,
            db_path=path("NOWAY_DB_PATH", state_dir / "noway.sqlite3"),
            upload_dir=path("NOWAY_UPLOAD_DIR", state_dir / "uploads"),
            max_upload_bytes=number("NOWAY_MAX_UPLOAD_BYTES", defaults.max_upload_bytes, int),
            processing_seconds=number(
                "NOWAY_PROCESSING_SECONDS", defaults.processing_seconds, float
            ),
            demo_seconds=number(
                "NOWAY_DEMO_SECONDS", defaults.demo_seconds, float
            ),
            job_retention_days=number(
                "NOWAY_JOB_RETENTION_DAYS", defaults.job_retention_days, int
            ),
            trash_retention_days=number(
                "NOWAY_TRASH_RETENTION_DAYS", defaults.trash_retention_days, int
            ),
            max_jobs=number("NOWAY_MAX_JOBS", defaults.max_jobs, int),
            share_base_url=(
                env.get("NOWAY_SHARE_BASE_URL") or defaults.share_base_url
            ).rstrip("/"),
            web_root=path("NOWAY_WEB_ROOT", defaults.web_root),
        )

    def prepare_directories(self) -> None:
        self.result_dir.mkdir(parents=True, exist_ok=True)
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.upload_dir.mkdir(parents=True, exist_ok=True)
