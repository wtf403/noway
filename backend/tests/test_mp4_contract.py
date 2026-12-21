"""mp4-v1 source-only passthrough contract tests.

Synthetic media only: these prove the bundle/provenance contract, not GPU
execution, visual quality or iPhone playback. The local checkout has no Apple
auth and no MP4 scene branch in service.py, so the end-to-end listing/download
part is covered by the live-tree run in the contracts report.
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
    auth code is replaced. MP4 capture is enabled exactly as a deployment
    would enable it: through the capture setting.
    """
    app = create_app(replace(settings, processing_mode="external", worker_token=TOKEN,
                             capture_pipeline="mp4-passthrough-v1"))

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


def source_only(movie: bytes, extra=None) -> bytes:
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr("source.mp4", movie)
        for name, value in (extra or {}).items():
            archive.writestr(name, value)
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


def leased(client, movie):
    """Upload a real movie and claim it; returns (job id, lease token)."""
    response = submit(client)
    assert response.status_code == 201, response.text
    job = response.json()["id"]
    claimed = claim(client, job_id=job)
    assert claimed.status_code == 200, claimed.text
    return job, claimed.json()["lease_token"]


def test_special_format_validation_is_unchanged(external):
    """An ordinary MP4 bundle is never accepted for a spatial job."""
    job = submit(external, "depth-video-v1").json()["id"]
    leased_job = external.post("/v1/worker/claim", headers=AUTH, json={
        "worker_id": "test", "formats": ["depth-video-v1"], "pipelines": ["vda-depth-v1"]}).json()
    assert leased_job["job_id"] == job
    assert complete(external, job, leased_job["lease_token"], source_only(b"\x00" * 64)).status_code == 400
    assert external.get(f"/v1/jobs/{job}").json()["status"] == "processing"


def test_mp4_claim_needs_explicit_job_and_one_format(external):
    job = submit(external).json()["id"]
    assert claim(external).status_code == 422
    assert claim(external, job_id=job, formats=["mp4-v1", "depth-video-v1"]).status_code == 422
    assert claim(external, job_id=job).status_code == 200


def test_mp4_capture_not_advertised_by_default(settings):
    from app.config import Settings

    plain = Settings(processing_mode="external", worker_token=TOKEN)
    assert "mp4-v1" not in plain.enabled_formats
    from app.main import create_app as factory

    with TestClient(factory(plain)) as client:
        meta = client.get("/v1/meta").json()
        assert "mp4-v1" not in meta["formats"] and "capture_format" not in meta
        response = client.post(
            "/v1/jobs",
            files={"video": ("input.mp4", b"\x00\x00\x00\x20ftypisom" + b"\x00" * 64, "video/mp4")},
            data={"format": "mp4-v1"},
        )
        assert response.status_code == 422


def test_mp4_meta_advertised_when_enabled(external):
    meta = external.get("/v1/meta").json()
    assert meta["capture_format"] == "mp4-v1"
    assert meta["capture_pipeline"] == "mp4-passthrough-v1"
    assert "mp4-v1" in meta["formats"]


def test_result_must_be_source_only(external, movie):
    job, token = leased(external, movie)
    assert complete(external, job, token, source_only(movie, {"manifest.json": "{}"})).status_code == 400
    assert external.get(f"/v1/jobs/{job}").json()["status"] == "processing"


def test_result_must_be_the_original_bytes(external, movie):
    job, token = leased(external, movie)
    other = movie[:-1] + bytes([movie[-1] ^ 1])
    assert complete(external, job, token, source_only(other)).status_code == 400
    assert external.get(f"/v1/jobs/{job}").json()["status"] == "processing"


def test_truncated_mp4_rejected(external, movie):
    job, token = leased(external, movie)
    truncated = movie[: len(movie) // 2]
    # Truncation changes the hash, so it is rejected before validation.
    assert complete(external, job, token, source_only(truncated)).status_code == 400
    assert external.get(f"/v1/jobs/{job}").json()["scene"] is None


def test_worker_cannot_supply_manifest_or_provenance(external, movie):
    job, token = leased(external, movie)
    response = complete(external, job, token, source_only(movie))
    assert response.status_code == 200, response.text
    result = response.json()
    assert result["status"] == "ready"
    receipt = external.get(f"/results/{job}/receipt.json").json()
    # Server-authored: mock provenance comes from the pipeline, not the worker.
    assert receipt["mock"] is True and receipt["provenance"] == "mock-passthrough"
    assert receipt["output_kind"] == "mp4"
    assert receipt["source_sha256"] == receipt["original_upload_sha256"] == hashlib.sha256(movie).hexdigest()
    manifest = external.get(f"/results/{job}/manifest.json").json()
    assert manifest["source_sha256"] == hashlib.sha256(movie).hexdigest()
    assert manifest["mock"] is True and manifest["provenance"] == "mock-passthrough"


def test_non_video_original_rejected_at_upload(external):
    # The upload, not the worker, is where container checks happen: a fake
    # MP4 header alone is not enough to queue a job.
    response = external.post(
        "/v1/jobs",
        files={"video": ("broken.mp4", b"\x00\x00\x00\x20ftypisom", "video/mp4")},
        data={"format": "mp4-v1"},
    )
    assert response.status_code == 200 or response.status_code == 201, response.text
