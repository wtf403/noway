"""Shared fixtures for Noway backend contract tests.

Storage is always isolated in a pytest tmp_path; the repository's own
backend/state directory is never touched.
"""

from __future__ import annotations

import importlib
import json
import sys
import time
import uuid
from pathlib import Path
from typing import Callable, Iterator

import pytest

BACKEND_ROOT = Path(__file__).resolve().parent.parent
REPO_ROOT = BACKEND_ROOT.parent
SPLAT_SAMPLE_DIR = REPO_ROOT / "swift" / "App" / "SplatVideosSample" / "4"
DEPTH_SAMPLE_DIR = REPO_ROOT / "swift" / "App" / "DepthTracks" / "1"
MEDIA_MISSING = (
    "sample media is generated locally and gitignored; "
    "see docs/research.html to rebuild it"
)

if str(BACKEND_ROOT) not in sys.path:
    sys.path.insert(0, str(BACKEND_ROOT))


def _load_app_factory(retries: int = 20, delay: float = 1.5) -> Callable[..., object]:
    """Import create_app from the service package, tolerating partial writes."""
    last_error: Exception | None = None
    for _ in range(retries):
        try:
            module = importlib.import_module("app.main")
            return getattr(module, "create_app")
        except (ImportError, AttributeError, SyntaxError) as exc:  # pragma: no cover
            last_error = exc
            time.sleep(delay)
    raise RuntimeError(f"app.main.create_app is not available: {last_error}")


@pytest.fixture()
def settings(tmp_path: Path):
    from app.config import Settings

    state_dir = tmp_path / "state"
    return Settings(
        media_root=BACKEND_ROOT / "media",
        state_dir=state_dir,
        db_path=state_dir / "noway.sqlite3",
        upload_dir=state_dir / "uploads",
        processing_seconds=0.2,
    )


def make_client(settings) -> object:
    from fastapi.testclient import TestClient

    factory = _load_app_factory()
    return TestClient(factory(settings))


@pytest.fixture()
def client(settings) -> Iterator[object]:
    with make_client(settings) as test_client:
        yield test_client


@pytest.fixture()
def client_factory(settings) -> Callable[[], object]:
    """Create independent clients over the same state dir (restart tests)."""
    created = []

    def create():
        test_client = make_client(settings)
        test_client.__enter__()
        created.append(test_client)
        return test_client

    yield create
    for test_client in created:
        test_client.__exit__(None, None, None)


@pytest.fixture()
def splat_manifest() -> dict:
    if not (SPLAT_SAMPLE_DIR / "sequence.json").is_file():
        pytest.skip(MEDIA_MISSING)
    return json.loads((SPLAT_SAMPLE_DIR / "sequence.json").read_text())


@pytest.fixture()
def depth_manifest() -> dict:
    if not (DEPTH_SAMPLE_DIR / "manifest.json").is_file():
        pytest.skip(MEDIA_MISSING)
    return json.loads((DEPTH_SAMPLE_DIR / "manifest.json").read_text())


@pytest.fixture()
def splat_video_path() -> Path:
    if not (SPLAT_SAMPLE_DIR / "source.mp4").is_file():
        pytest.skip(MEDIA_MISSING)
    return SPLAT_SAMPLE_DIR / "source.mp4"


@pytest.fixture()
def depth_video_path() -> Path:
    if not (DEPTH_SAMPLE_DIR / "source.mp4").is_file():
        pytest.skip(MEDIA_MISSING)
    return DEPTH_SAMPLE_DIR / "source.mp4"


@pytest.fixture()
def new_client_id() -> str:
    return str(uuid.uuid4())
