"""Contract tests for the Noway local mock backend (outputs/noway-team/contract.md)."""

from __future__ import annotations

import hashlib
import json
import time
import uuid
from pathlib import Path
from urllib.parse import urljoin, urlparse

import pytest

TERMINAL = {"ready", "failed"}


def wait_for_job(client, job_id: str, timeout: float = 15.0) -> dict:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        response = client.get(f"/v1/jobs/{job_id}")
        assert response.status_code == 200, response.text
        last = response.json()
        if last["status"] in TERMINAL:
            return last
        time.sleep(0.1)
    raise AssertionError(f"job {job_id} not terminal within {timeout}s: {last}")


def submit(client, video: Path, **fields):
    data = {k: str(v) for k, v in fields.items() if v is not None}
    with video.open("rb") as handle:
        return client.post(
            "/v1/jobs",
            data=data,
            files={"video": (video.name, handle, "video/mp4")},
        )


def assert_job_shape(job: dict) -> None:
    assert set(job) >= {"id", "status", "progress", "scene", "error"}
    assert job["status"] in {"queued", "processing", "ready", "failed"}
    assert isinstance(job["progress"], (int, float)) and 0.0 <= job["progress"] <= 1.0
    if job["status"] == "ready":
        assert job["scene"] is not None and job["error"] is None
    if job["status"] == "failed":
        assert job["error"]


def assert_scene_shape(scene: dict, fmt: str) -> None:
    assert set(scene) >= {
        "id",
        "city",
        "caption",
        "captured_at",
        "is_mock",
        "format",
        "manifest_url",
        "source_url",
        "cover_url",
    }
    assert scene["is_mock"] is True
    assert scene["format"] == fmt
    assert isinstance(scene["manifest_url"], str) and scene["manifest_url"]
    assert isinstance(scene["source_url"], str) and scene["source_url"]


# --- health -------------------------------------------------------------


def test_health(client):
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json() == {"status": "ok", "mode": "mock"}


# --- catalog ------------------------------------------------------------


def test_scenes_catalog(client):
    response = client.get("/v1/scenes")
    assert response.status_code == 200
    body = response.json()
    assert isinstance(body["scenes"], list)
    for scene in body["scenes"]:
        assert scene["is_mock"] is True
        assert scene["format"] in {"splat-video-v1", "depth-video-v1"}


def test_scenes_carry_first_frame_description_in_v2(client):
    assert client.get("/v1/scenes").json()["scenes"]
    v2 = client.get("/v1/scenes", headers={"X-Noway-Contract-Version": "2"}).json()
    v1 = client.get("/v1/scenes").json()
    assert all("first_frame_description" not in scene for scene in v1["scenes"])
    # Every bundled sample clip has a described first frame.
    for scene in v2["scenes"]:
        description = scene["first_frame_description"]
        assert isinstance(description, str) and description.strip(), scene


# --- community feed -----------------------------------------------------


def test_feed_starts_with_catalog(client):
    response = client.get("/v1/feed")
    assert response.status_code == 200, response.text
    body = response.json()
    assert body["scenes"], body
    assert all(scene["is_mock"] is True for scene in body["scenes"])
    assert body["next_cursor"] is None


def test_feed_includes_uploaded_scene_with_owner(client, splat_video_path):
    owner = "guest-feed-owner"
    client_id = str(uuid.uuid4())
    response = submit(client, splat_video_path, client_id=client_id, owner=owner,
                      city="Riyadh")
    assert response.status_code in (200, 201, 202), response.text
    final = wait_for_job(client, response.json()["id"])
    assert final["status"] == "ready", final
    assert final["scene"]["owner"] == owner

    scenes = client.get("/v1/feed").json()["scenes"]
    assert any(scene["id"] == final["scene"]["id"] for scene in scenes)


def test_feed_owner_defaults_to_client_id(client, splat_video_path):
    client_id = str(uuid.uuid4())
    response = submit(client, splat_video_path, client_id=client_id)
    final = wait_for_job(client, response.json()["id"])
    assert final["scene"]["owner"] == client_id


def test_feed_paginates(client, splat_video_path):
    for _ in range(2):
        response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
        wait_for_job(client, response.json()["id"])
    seen = []
    cursor = None
    for _ in range(10):
        params = {"limit": 2}
        if cursor:
            params["cursor"] = cursor
        body = client.get("/v1/feed", params=params).json()
        seen.extend(scene["id"] for scene in body["scenes"])
        cursor = body["next_cursor"]
        if cursor is None:
            break
    assert len(seen) == len(set(seen))
    assert len(seen) >= 3


def test_feed_rejects_bad_cursor_and_limit(client):
    assert client.get("/v1/feed", params={"cursor": "nope"}).status_code == 400
    assert client.get("/v1/feed", params={"limit": 0}).status_code == 422
    assert client.get("/v1/feed", params={"limit": 101}).status_code == 422


def test_my_scenes_filters_by_owner(client, splat_video_path):
    mine = "owner-a"
    other = "owner-b"
    wait_for_job(client, submit(client, splat_video_path, client_id=str(uuid.uuid4()),
                                owner=mine).json()["id"])
    wait_for_job(client, submit(client, splat_video_path, client_id=str(uuid.uuid4()),
                                owner=other).json()["id"])
    scenes = client.get("/v1/me/scenes", params={"owner": mine}).json()["scenes"]
    assert scenes and all(scene["owner"] == mine for scene in scenes)


def test_demo_travelers_are_seeded_once(client):
    # Both formats must be in the catalog: the travelers rotate over splat and
    # depth samples, and a partial catalog would silently seed only some of them.
    formats = {scene["format"] for scene in client.get("/v1/feed").json()["scenes"]}
    assert {"splat-video-v1", "depth-video-v1"} <= formats
    handles = {scene["owner"] for scene in client.get("/v1/feed").json()["scenes"]}
    assert {"marina.p", "kenji_w", "sofia.r"} <= handles
    first = [scene["id"] for scene in client.get("/v1/feed").json()["scenes"]]
    # A second client on the same database must not duplicate the seeds.
    from conftest import make_client
    with make_client(client.app.state.settings) as again:
        assert [scene["id"] for scene in again.get("/v1/feed").json()["scenes"]] == first


def test_demo_travelers_are_not_me(client):
    for handle in ("marina.p", "kenji_w"):
        mine = client.get("/v1/me/scenes", params={"owner": handle}).json()["scenes"]
        assert mine == []


def test_scene_lookup_by_id(client, splat_video_path):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
    final = wait_for_job(client, response.json()["id"])
    scene_id = final["scene"]["id"]
    found = client.get(f"/v1/scenes/{scene_id}")
    assert found.status_code == 200, found.text
    assert found.json()["id"] == scene_id
    assert client.get(f"/v1/scenes/{uuid.uuid4()}").status_code == 404


def test_invalid_owner_rejected(client, splat_video_path):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()),
                      owner="bad/../owner")
    assert 400 <= response.status_code < 500, response.text


# --- multipart upload and progression ------------------------------------


def test_upload_splat_job_progresses_to_ready(client, splat_video_path):
    response = submit(
        client,
        splat_video_path,
        city="Riyadh",
        captured_at="2026-12-13T10:00:00Z",
        client_id=str(uuid.uuid4()),
    )
    assert response.status_code in (200, 201, 202), response.text
    job = response.json()
    assert_job_shape(job)
    assert job["status"] in {"queued", "processing", "ready"}

    final = wait_for_job(client, job["id"])
    assert final["status"] == "ready", final
    assert final["progress"] == pytest.approx(1.0)
    assert_scene_shape(final["scene"], "splat-video-v1")
    assert final["scene"]["city"] == "Riyadh"


def test_upload_depth_format(client, depth_video_path):
    response = submit(
        client,
        depth_video_path,
        format="depth-video-v1",
        client_id=str(uuid.uuid4()),
    )
    assert response.status_code in (200, 201, 202), response.text
    final = wait_for_job(client, response.json()["id"])
    assert final["status"] == "ready", final
    assert_scene_shape(final["scene"], "depth-video-v1")


def test_optional_fields_absent(client, splat_video_path):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
    assert response.status_code in (200, 201, 202), response.text
    final = wait_for_job(client, response.json()["id"])
    assert final["status"] == "ready", final


def test_idempotent_client_id(client, splat_video_path):
    client_id = str(uuid.uuid4())
    first = submit(client, splat_video_path, client_id=client_id)
    second = submit(client, splat_video_path, client_id=client_id)
    assert first.status_code in (200, 201, 202), first.text
    assert second.status_code in (200, 201, 202), second.text
    assert first.json()["id"] == second.json()["id"]

    scenes_before = len(client.get("/v1/scenes").json()["scenes"])
    wait_for_job(client, first.json()["id"])
    # Idempotent retry must not create a second job.
    third = submit(client, splat_video_path, client_id=client_id)
    assert third.json()["id"] == first.json()["id"]
    assert len(client.get("/v1/scenes").json()["scenes"]) - scenes_before <= 1


# --- bad input ----------------------------------------------------------


def test_missing_video_rejected(client, new_client_id):
    response = client.post("/v1/jobs", data={"client_id": new_client_id})
    assert 400 <= response.status_code < 500, response.text


def test_invalid_client_id_rejected(client, splat_video_path):
    response = submit(client, splat_video_path, client_id="not-a-uuid")
    assert 400 <= response.status_code < 500, response.text


def test_mp4_detected_by_brand_without_content_type(client, new_client_id):
    # A real MP4 header: size, "ftyp", then the brand. The upload must be
    # accepted even when the client sends no video content type.
    head = b"\x00\x00\x00\x20ftypisom\x00\x00\x02\x00isomiso2avc1mp41"
    response = client.post(
        "/v1/jobs",
        data={"client_id": new_client_id},
        files={"video": ("clip.mp4", head + b"\x00" * 64, "application/octet-stream")},
    )
    assert response.status_code in (200, 201, 202), response.text


def test_invalid_captured_at_rejected(client, splat_video_path):
    response = submit(
        client,
        splat_video_path,
        client_id=str(uuid.uuid4()),
        captured_at="yesterday-ish",
    )
    assert 400 <= response.status_code < 500, response.text


def test_unknown_format_rejected(client, splat_video_path):
    response = submit(
        client,
        splat_video_path,
        client_id=str(uuid.uuid4()),
        format="mesh-v2",
    )
    assert 400 <= response.status_code < 500, response.text


def test_unknown_job_404(client):
    response = client.get(f"/v1/jobs/{uuid.uuid4()}")
    assert response.status_code == 404


# --- bounds -------------------------------------------------------------


def test_upload_size_limit(settings, splat_video_path):
    from app.config import Settings

    from conftest import make_client

    limited = Settings(
        media_root=settings.media_root,
        state_dir=settings.state_dir,
        db_path=settings.db_path,
        upload_dir=settings.upload_dir,
        processing_seconds=settings.processing_seconds,
        max_upload_bytes=1024,
    )
    with make_client(limited) as limited_client:
        response = submit(limited_client, splat_video_path, client_id=str(uuid.uuid4()))
        assert response.status_code == 413, response.text
    # Rejected upload must not leave a job behind.
    assert client_job_count(limited) == 0


def client_job_count(settings) -> int:
    import sqlite3

    if not settings.db_path.exists():
        return 0
    with sqlite3.connect(settings.db_path) as connection:
        # Seeded demo travelers are not uploads; count real jobs only.
        return int(connection.execute("SELECT COUNT(*) FROM jobs WHERE seed_demo = 0").fetchone()[0])


def test_empty_video_rejected(client):
    response = client.post(
        "/v1/jobs",
        data={"client_id": str(uuid.uuid4())},
        files={"video": ("empty.mp4", b"", "video/mp4")},
    )
    assert 400 <= response.status_code < 500, response.text


def test_non_video_content_rejected(client):
    response = client.post(
        "/v1/jobs",
        data={"client_id": str(uuid.uuid4())},
        files={"video": ("notes.txt", b"just some text", "text/plain")},
    )
    assert 400 <= response.status_code < 500, response.text


def test_city_length_bound(client, splat_video_path):
    response = submit(client, splat_video_path, city="x" * 121, client_id=str(uuid.uuid4()))
    assert 400 <= response.status_code < 500, response.text
    ok = submit(client, splat_video_path, city="x" * 120, client_id=str(uuid.uuid4()))
    assert ok.status_code in (200, 201, 202), ok.text


def test_client_id_format_conflict(client, splat_video_path):
    client_id = str(uuid.uuid4())
    first = submit(client, splat_video_path, client_id=client_id)
    assert first.status_code in (200, 201, 202)
    conflict = submit(
        client, splat_video_path, client_id=client_id, format="depth-video-v1"
    )
    assert conflict.status_code == 409, conflict.text


# --- owner job list -----------------------------------------------------


def test_owner_jobs_lists_only_that_owner(client, splat_video_path):
    owner = str(uuid.uuid4())
    other = str(uuid.uuid4())
    mine = submit(client, splat_video_path, client_id=owner, owner=owner)
    submit(client, splat_video_path, client_id=other, owner=other)

    response = client.get("/v1/jobs", params={"owner": owner})
    assert response.status_code == 200, response.text
    jobs = response.json()["jobs"]
    assert [job["id"] for job in jobs] == [mine.json()["id"]]
    assert jobs[0]["status"] in {"queued", "processing", "ready"}


def test_owner_jobs_filters_by_status(client, splat_video_path):
    owner = str(uuid.uuid4())
    created = submit(client, splat_video_path, client_id=owner, owner=owner)
    wait_for_job(client, created.json()["id"])

    active = client.get(
        "/v1/jobs", params={"owner": owner, "status": "queued,processing"}
    ).json()["jobs"]
    assert active == []
    ready = client.get("/v1/jobs", params={"owner": owner, "status": "ready"}).json()["jobs"]
    assert [job["id"] for job in ready] == [created.json()["id"]]


def test_owner_jobs_rejects_a_bad_owner(client):
    response = client.get("/v1/jobs", params={"owner": "bad/owner"})
    assert 400 <= response.status_code < 500, response.text


# --- removing clips -----------------------------------------------------


def owned_ready_job(client, video: Path, owner: str) -> dict:
    response = submit(client, video, client_id=owner, owner=owner, city="Riyadh")
    assert response.status_code in (200, 201), response.text
    job = wait_for_job(client, response.json()["id"])
    assert job["status"] == "ready", job
    return job


def test_archived_clip_is_hidden_and_listed_in_archive(client, splat_video_path):
    owner = str(uuid.uuid4())
    job = owned_ready_job(client, splat_video_path, owner)
    scene_id = job["scene"]["id"]
    assert client.get(f"/v1/jobs/{job['id']}").status_code == 200

    response = client.delete(f"/v1/jobs/{job['id']}", params={"owner": owner})
    assert response.status_code == 204, response.text

    assert client.get(f"/v1/jobs/{job['id']}").status_code == 404
    assert client.get(f"/v1/scenes/{scene_id}").status_code == 404
    feed_ids = {scene["id"] for scene in client.get("/v1/feed").json()["scenes"]}
    assert scene_id not in feed_ids
    assert client.get("/v1/me/scenes", params={"owner": owner}).json()["scenes"] == []
    assert client.get("/v1/jobs", params={"owner": owner}).json()["jobs"] == []

    trash = client.get("/v1/me/trash", params={"owner": owner}).json()["entries"]
    assert [entry["job"]["id"] for entry in trash] == [job["id"]]
    # An archive does not expire: it lives until its account is deleted.
    assert trash[0]["days_left"] > 3650
    assert trash[0]["restore_deadline"] > trash[0]["deleted_at"]
    # The archived entry still carries its scene, so the app can show a cover.
    assert trash[0]["job"]["scene"]["id"] == scene_id

    # Archiving it again is harmless, not an error.
    assert client.delete(f"/v1/jobs/{job['id']}", params={"owner": owner}).status_code == 204


def test_removed_clip_can_be_restored(client, splat_video_path):
    owner = str(uuid.uuid4())
    job = owned_ready_job(client, splat_video_path, owner)
    client.delete(f"/v1/jobs/{job['id']}", params={"owner": owner})

    restored = client.post(f"/v1/jobs/{job['id']}/restore", params={"owner": owner})
    assert restored.status_code == 200, restored.text
    assert restored.json()["id"] == job["id"]
    assert restored.json()["status"] == "ready"

    assert client.get(f"/v1/jobs/{job['id']}").status_code == 200
    assert client.get("/v1/me/trash", params={"owner": owner}).json()["entries"] == []
    assert [scene["id"] for scene in
            client.get("/v1/me/scenes", params={"owner": owner}).json()["scenes"]] == [job["scene"]["id"]]
    # Restoring a kept clip is harmless too.
    assert client.post(f"/v1/jobs/{job['id']}/restore", params={"owner": owner}).status_code == 200


def test_remove_requires_the_owner(client, splat_video_path):
    owner = str(uuid.uuid4())
    job = owned_ready_job(client, splat_video_path, owner)
    other = str(uuid.uuid4())

    assert client.delete(f"/v1/jobs/{job['id']}", params={"owner": other}).status_code == 404
    assert client.delete(f"/v1/jobs/{job['id']}").status_code == 422  # owner is required
    assert client.delete(f"/v1/jobs/{uuid.uuid4()}", params={"owner": owner}).status_code == 404
    assert client.post(f"/v1/jobs/{job['id']}/restore", params={"owner": other}).status_code == 404
    # Nothing was removed by the rejected calls.
    assert client.get(f"/v1/jobs/{job['id']}").status_code == 200
    assert client.get("/v1/me/trash", params={"owner": owner}).json()["entries"] == []


# --- retrying one clip in place -----------------------------------------


def test_retry_resumes_the_same_job_without_a_second_copy(client, settings, splat_video_path):
    """Retry is a resume: one job row, one upload, no new job or scene."""
    import sqlite3

    owner = str(uuid.uuid4())
    job = owned_ready_job(client, splat_video_path, owner)
    job_id = job["id"]
    # Force the state a worker failure leaves: failed, with the upload kept.
    with sqlite3.connect(settings.db_path) as connection:
        connection.execute(
            "UPDATE jobs SET status='failed', error='worker lost', attempts=2 WHERE id=?", (job_id,))
    assert client.get(f"/v1/jobs/{job_id}").json()["status"] == "failed"

    retried = client.post(f"/v1/jobs/{job_id}/retry")
    assert retried.status_code == 200, retried.text
    assert retried.json()["id"] == job_id
    assert retried.json()["status"] in ("queued", "processing")

    # Same row, same upload, and the dispatcher may claim it again.
    with sqlite3.connect(settings.db_path) as connection:
        connection.row_factory = sqlite3.Row
        row = connection.execute(
            "SELECT attempts, dispatched_at, next_attempt_at FROM jobs WHERE id=?", (job_id,)).fetchone()
        uploads = connection.execute(
            "SELECT COUNT(*) FROM uploads WHERE job_id=?", (job_id,)).fetchone()[0]
        leases = connection.execute(
            "SELECT COUNT(*) FROM worker_leases WHERE job_id=?", (job_id,)).fetchone()[0]
    assert (row["attempts"], row["dispatched_at"], row["next_attempt_at"]) == (0, None, None)
    assert uploads == 1 and leases == 0
    # Retrying a job that is already on its way changes nothing.
    assert client.post(f"/v1/jobs/{job_id}/retry").json()["id"] == job_id
    assert client.post(f"/v1/jobs/{uuid.uuid4()}/retry").status_code == 404


def test_retry_of_a_cancelled_job_requeues_it(client, splat_video_path):
    owner = str(uuid.uuid4())
    created = submit(client, splat_video_path, client_id=owner, owner=owner)
    job_id = created.json()["id"]
    cancelled = client.post(f"/v1/jobs/{job_id}/cancel")
    assert cancelled.json()["status"] == "cancelled"
    retried = client.post(f"/v1/jobs/{job_id}/retry")
    assert retried.status_code == 200, retried.text
    assert retried.json()["id"] == job_id
    assert retried.json()["status"] in ("queued", "processing")


def test_removed_clip_hides_its_share_and_cannot_be_shared(client, splat_video_path):
    owner = str(uuid.uuid4())
    job = owned_ready_job(client, splat_video_path, owner)
    code = client.post("/v1/shares", data={"job_id": job["id"]}).json()["code"]
    assert client.get(f"/v1/shares/{code}").status_code == 200

    client.delete(f"/v1/jobs/{job['id']}", params={"owner": owner})
    assert client.get(f"/v1/shares/{code}").status_code == 404
    assert client.get(f"/{code}").status_code == 404
    assert client.post("/v1/shares", data={"job_id": job["id"]}).status_code == 404

    client.post(f"/v1/jobs/{job['id']}/restore", params={"owner": owner})
    assert client.get(f"/v1/shares/{code}").status_code == 200


def test_removing_a_running_clip_stops_it(client, settings, splat_video_path):
    from conftest import make_client
    from app.config import Settings

    slow = Settings(
        media_root=settings.media_root, state_dir=settings.state_dir,
        db_path=settings.db_path, upload_dir=settings.upload_dir, processing_seconds=30.0,
    )
    owner = str(uuid.uuid4())
    with make_client(slow) as slow_client:
        created = submit(slow_client, splat_video_path, client_id=owner, owner=owner)
        job_id = created.json()["id"]
        assert slow_client.delete(f"/v1/jobs/{job_id}", params={"owner": owner}).status_code == 204
        trashed = slow_client.get("/v1/me/trash", params={"owner": owner}).json()["entries"]
        assert trashed[0]["job"]["status"] == "cancelled"
        # Time passing never turns a removed clip ready again.
        time.sleep(0.4)
        assert slow_client.get(f"/v1/jobs/{job_id}").status_code == 404


def test_archive_is_kept_past_the_old_trash_retention(settings, splat_video_path):
    from conftest import make_client
    from app.config import Settings

    owner = str(uuid.uuid4())
    short = Settings(
        media_root=settings.media_root, state_dir=settings.state_dir,
        db_path=settings.db_path, upload_dir=settings.upload_dir,
        processing_seconds=0.2, trash_retention_days=0,
    )
    with make_client(short) as client:
        job = owned_ready_job(client, splat_video_path, owner)
        client.delete(f"/v1/jobs/{job['id']}", params={"owner": owner})
        # The old 30-day trash retention no longer applies to an archive.
        assert [entry["job"]["id"] for entry in
                client.get("/v1/me/trash", params={"owner": owner}).json()["entries"]] == [job["id"]]
        restored = client.post(f"/v1/jobs/{job['id']}/restore", params={"owner": owner})
        assert restored.status_code == 200, restored.text
        assert client.get(f"/v1/jobs/{job['id']}").status_code == 200


def test_archive_written_by_the_old_trash_is_still_restorable(settings, splat_video_path):
    from conftest import make_client
    from app.config import Settings

    owner = str(uuid.uuid4())
    with make_client(settings) as client:
        job = owned_ready_job(client, splat_video_path, owner)
        client.delete(f"/v1/jobs/{job['id']}", params={"owner": owner})
        # An older backend stamped a real deadline, already in the past.
        service = client.app.state.service
        with service.db.transaction() as connection:
            connection.execute(
                "UPDATE jobs SET restore_deadline = ? WHERE id = ?",
                ("2000-01-01T00:00:00+00:00", job["id"]),
            )
        restored = client.post(f"/v1/jobs/{job['id']}/restore", params={"owner": owner})
        assert restored.status_code == 200, restored.text
        assert client.get(f"/v1/jobs/{job['id']}").status_code == 200


def test_cors_allows_removing_from_an_allowed_origin(client, splat_video_path):
    origin = "http://127.0.0.1:8766"  # the default allowed origin
    preflight = client.options(
        "/v1/jobs/x",
        headers={"Origin": origin, "Access-Control-Request-Method": "DELETE",
                 "Access-Control-Request-Headers": "X-Noway-Contract-Version"},
    )
    assert preflight.status_code == 204, preflight.text
    assert preflight.headers["access-control-allow-origin"] == origin
    assert "DELETE" in preflight.headers["access-control-allow-methods"]

    owner = str(uuid.uuid4())
    job = owned_ready_job(client, splat_video_path, owner)
    removed = client.delete(
        f"/v1/jobs/{job['id']}", params={"owner": owner}, headers={"Origin": origin}
    )
    assert removed.status_code == 204
    assert removed.headers["access-control-allow-origin"] == origin

    # A page from another origin gets no permission for the write.
    refused = client.delete(
        f"/v1/jobs/{job['id']}", params={"owner": owner},
        headers={"Origin": "https://evil.example"},
    )
    assert refused.headers.get("access-control-allow-origin") is None


# --- persistence --------------------------------------------------------


def test_jobs_and_catalog_survive_restart(client_factory, splat_video_path):
    first_client = client_factory()
    response = submit(first_client, splat_video_path, client_id=str(uuid.uuid4()))
    job_id = response.json()["id"]
    wait_for_job(first_client, job_id)
    scenes = first_client.get("/v1/scenes").json()["scenes"]

    second_client = client_factory()  # same state dir, fresh app instance
    restored = second_client.get(f"/v1/jobs/{job_id}")
    assert restored.status_code == 200
    assert restored.json()["status"] == "ready"
    assert len(second_client.get("/v1/scenes").json()["scenes"]) == len(scenes)


# --- manifest/media serving ---------------------------------------------


def _get_manifest(client, scene: dict) -> dict:
    response = client.get(scene["manifest_url"])
    assert response.status_code == 200, response.text
    return json.loads(response.content)


def test_splat_manifest_matches_sample(client, splat_video_path, splat_manifest):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
    final = wait_for_job(client, response.json()["id"])
    manifest = _get_manifest(client, final["scene"])
    assert manifest["format"] == "splat32"
    assert manifest["frames"] and len(manifest["frames"]) == splat_manifest["frameCount"]
    expected = [frame["file"] for frame in splat_manifest["frames"]]
    assert [frame["file"] for frame in manifest["frames"]] == expected


def test_depth_manifest_matches_sample(client, depth_video_path, depth_manifest):
    response = submit(
        client,
        depth_video_path,
        format="depth-video-v1",
        client_id=str(uuid.uuid4()),
    )
    final = wait_for_job(client, response.json()["id"])
    manifest = _get_manifest(client, final["scene"])
    assert manifest["depth"] == depth_manifest["depth"]
    assert manifest["source"] == depth_manifest["source"]


def test_manifest_media_files_served(client, splat_video_path, splat_manifest):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
    final = wait_for_job(client, response.json()["id"])
    manifest_url = final["scene"]["manifest_url"]
    manifest = _get_manifest(client, final["scene"])
    base = manifest_url.rsplit("/", 1)[0] + "/"
    # Check the first frame and source video resolve through relative names.
    first_frame = manifest["frames"][0]
    frame_response = client.get(urljoin(base, first_frame["file"]))
    assert frame_response.status_code == 200, frame_response.text
    assert len(frame_response.content) == first_frame["bytes"]
    assert hashlib.sha256(frame_response.content).hexdigest() == first_frame["sha256"]

    source_response = client.get(urljoin(base, manifest["video"]))
    assert source_response.status_code == 200


def test_traversal_and_absolute_paths_rejected(client, splat_video_path):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
    final = wait_for_job(client, response.json()["id"])
    base = final["scene"]["manifest_url"].rsplit("/", 1)[0] + "/"
    for probe in ("../../app/config.py", "..%2f..%2fapp%2fconfig.py", "/etc/passwd"):
        got = client.get(base + probe)
        assert got.status_code in (400, 403, 404), (probe, got.status_code)
        assert b"Settings" not in got.content


def test_uploaded_file_not_served_as_output(client, splat_video_path):
    payload = b"RAW-UPLOAD-MARKER" * 1024
    response = client.post(
        "/v1/jobs",
        data={"client_id": str(uuid.uuid4())},
        files={"video": ("clip.mp4", payload, "video/mp4")},
    )
    assert response.status_code in (200, 201, 202), response.text
    final = wait_for_job(client, response.json()["id"])
    assert final["status"] == "ready"
    assert final["scene"]["is_mock"] is True
    source = client.get(final["scene"]["source_url"])
    assert b"RAW-UPLOAD-MARKER" not in source.content


# --- Range requests -----------------------------------------------------


def test_range_request_on_source(client, splat_video_path):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
    final = wait_for_job(client, response.json()["id"])
    full = client.get(final["scene"]["source_url"])
    assert full.status_code == 200
    total = len(full.content)
    assert total > 1024

    ranged = client.get(final["scene"]["source_url"], headers={"Range": "bytes=0-99"})
    assert ranged.status_code == 206, ranged.text
    assert ranged.headers.get("content-range") == f"bytes 0-99/{total}"
    assert len(ranged.content) == 100
    assert ranged.content == full.content[:100]


def test_suffix_range_and_head(client, splat_video_path):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
    final = wait_for_job(client, response.json()["id"])
    url = final["scene"]["source_url"]
    total = len(client.get(url).content)

    suffix = client.get(url, headers={"Range": "bytes=-50"})
    assert suffix.status_code == 206
    assert suffix.headers.get("content-range") == f"bytes {total - 50}-{total - 1}/{total}"
    assert len(suffix.content) == 50

    plain = client.get(url)
    assert plain.status_code == 200
    assert plain.headers.get("accept-ranges") == "bytes"


def test_unsatisfiable_range(client, splat_video_path):
    response = submit(client, splat_video_path, client_id=str(uuid.uuid4()))
    final = wait_for_job(client, response.json()["id"])
    ranged = client.get(
        final["scene"]["source_url"],
        headers={"Range": "bytes=999999999-1000000000"},
    )
    assert ranged.status_code == 416


# --- fixture compatibility ---------------------------------------------


def test_captured_at_echoed_and_catalog_includes_ready_job(client, splat_video_path):
    captured = "2026-12-13T10:00:00Z"
    before = len(client.get("/v1/scenes").json()["scenes"])
    response = submit(
        client,
        splat_video_path,
        captured_at=captured,
        client_id=str(uuid.uuid4()),
    )
    final = wait_for_job(client, response.json()["id"])
    assert final["scene"]["captured_at"].startswith("2026-12-13T10:00:00")
    scenes = client.get("/v1/scenes").json()["scenes"]
    assert len(scenes) == before + 1
    assert any(scene["id"] == final["scene"]["id"] for scene in scenes)


def test_progress_is_bounded_while_processing(settings, splat_video_path):
    from app.config import Settings

    from conftest import make_client

    slow = Settings(
        media_root=settings.media_root,
        state_dir=settings.state_dir,
        db_path=settings.db_path,
        upload_dir=settings.upload_dir,
        processing_seconds=2.0,
    )
    with make_client(slow) as slow_client:
        response = submit(slow_client, splat_video_path, client_id=str(uuid.uuid4()))
        job_id = response.json()["id"]
        seen = []
        for _ in range(15):
            job = slow_client.get(f"/v1/jobs/{job_id}").json()
            assert_job_shape(job)
            seen.append(job["progress"])
            if job["status"] in TERMINAL:
                break
            time.sleep(0.15)
        assert seen == sorted(seen), seen
        assert any(0 < value < 1 for value in seen), seen


def test_splat32_fixture_compatibility(splat_manifest, splat_video_path):
    assert splat_manifest["format"] == "splat32"
    for frame in splat_manifest["frames"]:
        path = splat_video_path.with_name(frame["file"])
        data = path.read_bytes()
        assert len(data) == frame["bytes"]
        assert hashlib.sha256(data).hexdigest() == frame["sha256"]


def test_depth_fixture_compatibility(depth_manifest, depth_video_path):
    directory = depth_video_path.parent
    for name in (depth_manifest["source"], depth_manifest["depth"]):
        assert (directory / name).is_file()


# --- share links (noway.video/<code>) ------------------------------------


def ready_job(client, video: Path) -> dict:
    response = submit(client, video, client_id=str(uuid.uuid4()), city="Riyadh")
    assert response.status_code in (200, 201), response.text
    return wait_for_job(client, response.json()["id"])


def test_share_creates_short_link(client, splat_video_path):
    job = ready_job(client, splat_video_path)
    response = client.post("/v1/shares", data={"job_id": job["id"]})
    assert response.status_code == 200, response.text
    share = response.json()
    assert set(share) >= {"code", "url", "scene", "created_at"}
    assert len(share["code"]) == 8
    assert share["url"] == f"https://noway.video/{share['code']}"
    assert share["scene"]["id"] == job["scene"]["id"]
    # The code never contains look-alike characters.
    assert not set(share["code"]) & set("0O1lI")


def test_share_is_idempotent_per_job(client, splat_video_path):
    job = ready_job(client, splat_video_path)
    first = client.post("/v1/shares", data={"job_id": job["id"]}).json()
    second = client.post("/v1/shares", data={"job_id": job["id"]}).json()
    assert first["code"] == second["code"]


def test_share_lookup_json_and_open_graph(client, splat_video_path):
    job = ready_job(client, splat_video_path)
    code = client.post("/v1/shares", data={"job_id": job["id"]}).json()["code"]

    data = client.get(f"/v1/shares/{code}")
    assert data.status_code == 200
    assert data.json()["code"] == code

    page = client.get(f"/{code}")
    assert page.status_code == 200
    assert page.headers["content-type"].startswith("text/html")
    html = page.text
    assert f'<meta property="og:url" content="https://noway.video/{code}">' in html
    assert '<meta property="og:title"' in html
    assert '<meta property="og:image"' in html
    assert '<meta property="og:video"' in html
    assert f'noway://share/{code}' in html
    assert job["scene"]["caption"] in html

    as_json = client.get(f"/{code}", headers={"accept": "application/json"})
    assert as_json.headers["content-type"].startswith("application/json")
    assert as_json.json()["code"] == code


def test_share_rejects_unready_and_unknown_jobs(client, settings, splat_video_path):
    missing = client.post("/v1/shares", data={"job_id": str(uuid.uuid4())})
    assert missing.status_code == 404

    from conftest import make_client
    from app.config import Settings

    slow = Settings(
        media_root=settings.media_root,
        state_dir=settings.state_dir,
        db_path=settings.db_path,
        upload_dir=settings.upload_dir,
        processing_seconds=30.0,
    )
    with make_client(slow) as slow_client:
        response = submit(slow_client, splat_video_path, client_id=str(uuid.uuid4()))
        early = slow_client.post("/v1/shares", data={"job_id": response.json()["id"]})
        assert early.status_code == 409


def test_share_revoke_hides_link(client, splat_video_path):
    job = ready_job(client, splat_video_path)
    code = client.post("/v1/shares", data={"job_id": job["id"]}).json()["code"]
    assert client.delete(f"/v1/shares/{code}").status_code == 204
    assert client.get(f"/v1/shares/{code}").status_code == 404
    assert client.get(f"/{code}").status_code == 404
    assert client.delete(f"/v1/shares/{code}").status_code == 404


def test_unknown_code_404(client):
    assert client.get("/2OXBi9kP").status_code == 404  # too short
    assert client.get("/2OXBi9kP5").status_code == 404  # valid shape, unknown


def test_landing_page_and_assets(client):
    page = client.get("/")
    assert page.status_code == 200
    assert "Noway" in page.text
    assert "https://noway.video" in page.text
    style = client.get("/assets/style.css")
    assert style.status_code == 200
    assert "text/css" in style.headers["content-type"]
    assert client.get("/assets/../index.html").status_code == 404
