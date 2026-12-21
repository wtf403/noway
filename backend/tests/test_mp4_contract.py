"""mp4-v1 passthrough contract tests.

Synthetic media only: these prove the bundle/ownership contract, not GPU
execution, visual quality or iPhone playback.
"""
from __future__ import annotations

import hashlib
import io
import json
import subprocess
import zipfile
from dataclasses import replace

import pytest
from fastapi.testclient import TestClient

from app.main import create_app

TOKEN = "worker-test-secret-" + "x" * 32
AUTH = {"Authorization": f"Bearer {TOKEN}"}


def ffmpeg_available() -> bool:
    try:
        subprocess.run(["ffmpeg", "-version"], capture_output=True, check=True, timeout=10)
        return True
    except (OSError, subprocess.SubprocessError):
        return False


pytestmark = pytest.mark.skipif(not ffmpeg_available(), reason="ffmpeg is required for MP4 media")


@pytest.fixture()
def movie(tmp_path) -> bytes:
    path = tmp_path / "movie.mp4"
    subprocess.run(
        ["ffmpeg", "-nostdin", "-loglevel", "error", "-f", "lavfi", "-i",
         "color=c=red:s=64x48:r=8:d=1", "-c:v", "libx264", "-threads", "1",
         "-pix_fmt", "yuv420p", str(path)],
        check=True, timeout=60,
    )
    return path.read_bytes()


@pytest.fixture()
def external(settings):
    """An external-mode app whose requests carry a verified test principal.

    Production auth sets ``request.state.principal`` only after verifying a
    session. The local checkout has no auth implementation, so this isolated
    test app adds a middleware that marks every request as one verified
    account. It never reads a client header or form field, and no production
    auth code is replaced.
    """
    app = create_app(replace(settings, processing_mode="external", worker_token=TOKEN))

    @app.middleware("http")
    async def test_principal(request, call_next):
        request.state.principal = "test-account"
        return await call_next(request)

    with TestClient(app) as client:
        yield client


def submit(client, fmt="mp4-v1", **fields):
    return client.post(
        "/v1/jobs",
        files={"video": ("input.mp4", b"\x00\x00\x00\x20ftypisom" + b"\x00" * 64, "video/mp4")},
        data={"format": fmt, **{k: str(v) for k, v in fields.items()}},
    )


def bundle(movie: bytes, name="source.mp4", doc=None, extra=None) -> bytes:
    manifest = {
        "version": 1, "format": "mp4-v1", "source": name,
        "source_bytes": len(movie), "source_sha256": hashlib.sha256(movie).hexdigest(),
        "mock": True, "provenance": "mock-passthrough",
    }
    if doc:
        manifest.update(doc)
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr("manifest.json", json.dumps(manifest))
        archive.writestr(name, movie)
        for extra_name, value in (extra or {}).items():
            archive.writestr(extra_name, value)
    return data.getvalue()


def claim(client, **body):
    payload = {"worker_id": "test", "formats": ["mp4-v1"], "pipelines": ["mp4-passthrough-v1"]}
    payload.update(body)
    return client.post("/v1/worker/claim", headers=AUTH, json=payload)


def complete(client, job, token, data):
    return client.post(
        f"/v1/worker/jobs/{job}/result", headers=AUTH,
        data={"lease_token": token},
        files={"bundle": ("result.zip", data, "application/zip")},
    )


def test_special_format_validation_is_unchanged(external):
    """An ordinary MP4 bundle is never accepted for a spatial job."""
    job = submit(external, "depth-video-v1").json()["id"]
    leased = external.post("/v1/worker/claim", headers=AUTH, json={
        "worker_id": "test", "formats": ["depth-video-v1"], "pipelines": ["vda-depth-v1"]}).json()
    assert leased["job_id"] == job
    movie = b"\x00" * 64
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr("manifest.json", json.dumps({
            "version": 1, "format": "mp4-v1", "source": "source.mp4",
            "source_bytes": len(movie), "source_sha256": hashlib.sha256(movie).hexdigest()}))
        archive.writestr("source.mp4", movie)
    assert complete(external, job, leased["lease_token"], data.getvalue()).status_code == 400
    assert external.get(f"/v1/jobs/{job}").json()["status"] == "processing"


@pytest.mark.parametrize("change", [
    {"version": 2}, {"format": "depth-video-v1"}, {"source": "other.mp4"},
    {"source_sha256": "0" * 64}, {"source_bytes": 1},
    {"mock": True, "provenance": "gpu"}, {"mock": None},
    {"provenance": None}, {"mock": False, "provenance": "mock-passthrough"},
])
def test_invalid_mp4_manifest_rejected(external, movie, change):
    job = submit(external).json()["id"]
    token = claim(external).json()["lease_token"]
    assert complete(external, job, token, bundle(movie, doc=change)).status_code == 400
    assert external.get(f"/v1/jobs/{job}").json()["scene"] is None


def test_mp4_source_must_match_manifest_hash(external, movie):
    job = submit(external).json()["id"]
    token = claim(external).json()["lease_token"]
    data = bundle(movie)
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        manifest = json.loads(archive.read("manifest.json"))
    manifest["source_sha256"] = hashlib.sha256(b"different").hexdigest()
    assert complete(external, job, token, bundle(movie, doc=manifest)).status_code == 400


def test_non_video_mp4_rejected(external, movie):
    job = submit(external).json()["id"]
    token = claim(external).json()["lease_token"]
    junk = b"not a movie"
    doc = {"source_bytes": len(junk), "source_sha256": hashlib.sha256(junk).hexdigest()}
    assert complete(external, job, token, bundle(junk, doc=doc)).status_code == 422


def test_truncated_mp4_rejected(external, movie):
    job = submit(external).json()["id"]
    token = claim(external).json()["lease_token"]
    truncated = movie[: len(movie) // 2]
    assert complete(external, job, token, bundle(truncated)).status_code == 422
    assert external.get(f"/v1/jobs/{job}").json()["scene"] is None


def test_mp4_result_is_private_and_marked_mock(external, movie):
    job = submit(external, owner="install-a").json()["id"]
    token = claim(external).json()["lease_token"]
    response = complete(external, job, token, bundle(movie))
    assert response.status_code == 200, response.text
    result = response.json()
    assert result["status"] == "ready"
    scene = result["scene"]
    assert scene["id"] == f"job-{job}" and scene["format"] == "mp4-v1"
    assert scene["manifest_url"] == f"/results/{job}/manifest.json"
    assert scene["source_url"] == f"/results/{job}/source.mp4"
    # No public catalog/feed/share exposure for private movies.
    assert all(s["id"] != scene["id"] for s in external.get("/v1/scenes").json()["scenes"])
    assert all(s["id"] != scene["id"] for s in external.get("/v1/feed").json()["scenes"])
    receipt = external.get(f"/results/{job}/receipt.json").json()
    assert receipt["mock"] is True and receipt["provenance"] == "mock-passthrough"
    assert receipt["output_kind"] == "mp4"
    assert external.get(scene["source_url"], headers={"Range": "bytes=0-8"}).status_code == 206


def test_claim_specific_job_id_is_eligible_only(external):
    first = submit(external, "depth-video-v1").json()["id"]
    second = submit(external, "depth-video-v1").json()["id"]
    splat = submit(external, "splat-video-v1").json()["id"]
    depth = {"worker_id": "test", "formats": ["depth-video-v1"], "pipelines": ["vda-depth-v1"]}
    # A job outside the caller's format/pipeline capability is never claimed.
    assert claim(external, job_id=splat, **depth).status_code == 204
    # FIFO is unchanged when no id is requested.
    assert claim(external, **depth).json()["job_id"] == first
    assert claim(external, job_id=second, **depth).json()["job_id"] == second
    assert claim(external, job_id=second, **depth).status_code == 204
    assert claim(external, job_id="0" * 8 + "-0000-0000-0000-" + "0" * 12, **depth).status_code == 204


# --- worker-module units, independent of dispatch-owned configuration -----


def write_mp4_bundle(directory, movie, doc=None):
    manifest = {
        "version": 1, "format": "mp4-v1", "source": "source.mp4",
        "source_bytes": len(movie), "source_sha256": hashlib.sha256(movie).hexdigest(),
        "mock": True, "provenance": "mock-passthrough",
    }
    if doc:
        manifest.update(doc)
    (directory / "manifest.json").write_text(json.dumps(manifest))
    (directory / "source.mp4").write_bytes(movie)
    return manifest


def test_validate_mp4_accepts_declared_mock(tmp_path, movie):
    from app.worker import validate_mp4

    write_mp4_bundle(tmp_path, movie)
    name, source, manifest = validate_mp4(tmp_path)
    assert (name, source) == ("manifest.json", "source.mp4")
    assert manifest["mock"] is True


@pytest.mark.parametrize("change", [
    {"source": "../source.mp4"}, {"source": "source.mov"},
    {"source_bytes": 0}, {"source_bytes": True},
    {"source_sha256": "A" * 64}, {"mock": "yes"},
    {"mock": True, "provenance": "t4-gpu"},
])
def test_validate_mp4_rejects(tmp_path, movie, change):
    from fastapi import HTTPException
    from app.worker import validate_mp4

    write_mp4_bundle(tmp_path, movie, change)
    with pytest.raises(HTTPException) as exc:
        validate_mp4(tmp_path)
    assert exc.value.status_code == 400


def test_validate_mp4_rejects_symlinked_source(tmp_path, movie):
    from fastapi import HTTPException
    from app.worker import validate_mp4

    write_mp4_bundle(tmp_path, movie)
    real = tmp_path / "real.mp4"
    (tmp_path / "source.mp4").rename(real)
    (tmp_path / "source.mp4").symlink_to(real)
    with pytest.raises(HTTPException):
        validate_mp4(tmp_path)
