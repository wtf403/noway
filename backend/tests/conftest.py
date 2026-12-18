"""Shared fixtures for Noway backend contract tests.

Storage is always isolated in a pytest tmp_path; the repository's own
backend/state directory is never touched.
"""

from __future__ import annotations

import hashlib
import importlib
import json
import shutil
import struct
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import Callable, Iterator

import pytest

BACKEND_ROOT = Path(__file__).resolve().parent.parent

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


@pytest.fixture(scope="session")
def fixture_media(tmp_path_factory) -> Path:
    """Build tiny deterministic synthetic media instead of using local Swift outputs."""
    root = tmp_path_factory.mktemp("catalog")
    sample_specs = (
        ("splat-video-v1", "4", "red"),
        ("depth-video-v1", "1", "blue"),
        ("depth-video-v1", "2", "green"),
    )
    for fmt, sid, colour in sample_specs:
        folder = root / fmt / sid
        folder.mkdir(parents=True)
        source = folder / "source.mp4"
        subprocess.run(
            ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
             f"color=c={colour}:s=64x48:r=8:d=1", "-c:v", "libx264",
             "-threads", "1", "-pix_fmt", "yuv420p", str(source)],
            check=True,
        )
        common = {"version": 1, "title": f"Synthetic {colour} fixture",
                  "fps": 8, "duration": 1, "sourceDuration": 1,
                  "width": 64, "height": 48}
        if fmt == "splat-video-v1":
            # One 32-byte synthetic splat, with the same listing contract as real output.
            name = "frame-0000.splat"
            frame = struct.pack("<6f8B", 0, 0, 1, 0.01, 0.01, 0.01,
                                255, 0, 0, 255, 255, 128, 128, 128)
            (folder / name).write_bytes(frame)
            manifest = dict(common, format="splat32", video=source.name, frameCount=1,
                            frames=[{"file": name, "bytes": len(frame),
                                     "sha256": hashlib.sha256(frame).hexdigest()}])
            filename = "sequence.json"
        else:
            # Catalog contracts serve these bytes; real HEVC validation is tested separately.
            depth = folder / "depth.mp4"
            shutil.copyfile(source, depth)
            manifest = dict(common, source=source.name, depth=depth.name, frameCount=8)
            filename = "manifest.json"
        (folder / filename).write_text(json.dumps(manifest), encoding="utf-8")
    return root


@pytest.fixture()
def settings(tmp_path: Path, fixture_media: Path, monkeypatch):
    from app.config import Settings
    from app.descriptions import DESCRIPTIONS

    for source in fixture_media.glob("*/*/source.mp4"):
        digest = hashlib.sha256(source.read_bytes()).hexdigest()
        monkeypatch.setitem(DESCRIPTIONS, digest, "Synthetic solid-colour fixture")
    state_dir = tmp_path / "state"
    return Settings(
        media_root=fixture_media,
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
def splat_video_path(fixture_media: Path) -> Path:
    return fixture_media / "splat-video-v1" / "4" / "source.mp4"


@pytest.fixture()
def depth_video_path(fixture_media: Path) -> Path:
    return fixture_media / "depth-video-v1" / "1" / "source.mp4"


@pytest.fixture()
def splat_manifest(splat_video_path: Path) -> dict:
    return json.loads(splat_video_path.with_name("sequence.json").read_text())


@pytest.fixture()
def depth_manifest(depth_video_path: Path) -> dict:
    return json.loads(depth_video_path.with_name("manifest.json").read_text())


@pytest.fixture()
def new_client_id() -> str:
    return str(uuid.uuid4())
