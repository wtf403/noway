"""Contract version negotiation: an old app keeps working on a new backend.

The backend may be rolled out before the app updates on a user's iPhone, so
every app-facing JSON response is rendered for the contract version the client
declares (or v1 when it declares nothing).
"""

from __future__ import annotations

import time
import uuid

import pytest

HEADER = "X-Noway-Contract-Version"

#: Fields only contract v2 adds. v1 responses must never leak them.
V2_ONLY = {"contract_version"}
#: Scene fields only contract v2 adds.
V2_ONLY_SCENE = V2_ONLY | {"first_frame_description"}


def get(client, path, version=None, **params):
    headers = {HEADER: str(version)} if version is not None else {}
    return client.get(path, params=params or None, headers=headers)


def submit(client, video, version=None, **fields):
    headers = {HEADER: str(version)} if version is not None else {}
    data = {k: str(v) for k, v in fields.items() if v is not None}
    with video.open("rb") as handle:
        return client.post(
            "/v1/jobs",
            data=data,
            files={"video": (video.name, handle, "video/mp4")},
            headers=headers,
        )


def wait_ready(client, job_id, version=None):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        job = get(client, f"/v1/jobs/{job_id}", version).json()
        if job["status"] in {"ready", "failed"}:
            return job
        time.sleep(0.1)
    raise AssertionError(f"job {job_id} not terminal")


# --- negotiation --------------------------------------------------------


def test_absent_header_is_the_legacy_v1_contract(client):
    response = client.get("/v1/scenes")
    assert response.status_code == 200
    assert response.headers[HEADER] == "1"
    body = response.json()
    assert not V2_ONLY & set(body)
    assert not V2_ONLY_SCENE & set(body["scenes"][0])


def test_declared_version_is_served_and_echoed(client):
    response = get(client, "/v1/scenes", 2)
    assert response.status_code == 200
    assert response.headers[HEADER] == "2"
    body = response.json()
    assert body["contract_version"] == 2
    assert body["scenes"] and body["scenes"][0]["contract_version"] == 2


def test_newer_app_on_older_backend_gets_latest(client):
    # A version above the latest is served the latest: deployments overlap.
    response = get(client, "/v1/scenes", 99)
    assert response.status_code == 200
    assert response.headers[HEADER] == "2"


def test_retired_version_is_rejected_with_410(client, monkeypatch):
    monkeypatch.setattr("app.contract.SUPPORTED_VERSIONS", (2,))
    response = get(client, "/v1/scenes", 1)
    assert response.status_code == 410
    body = response.json()
    assert body["status"] == 410
    assert body["supported_versions"] == [2]
    assert body["latest_contract_version"] == 2


@pytest.mark.parametrize("raw", ["0", "-3", "two", "1.5"])
def test_malformed_version_is_rejected_with_400(client, raw):
    response = client.get("/v1/scenes", headers={HEADER: raw})
    assert response.status_code == 400
    body = response.json()
    assert body["status"] == 400
    assert body["supported_versions"]


def test_unversioned_surfaces_are_untouched(client):
    for response in (client.get("/health"), client.get("/")):
        assert HEADER not in response.headers
    media = client.get("/media/depth-video-v1/1/manifest.json")
    assert media.status_code == 200
    assert HEADER not in media.headers


def test_v1_errors_keep_the_exact_legacy_shape(client):
    body = client.get(f"/v1/jobs/{uuid.uuid4()}").json()
    assert set(body) == {"error", "status"}


def test_v2_errors_carry_the_version(client):
    response = get(client, f"/v1/jobs/{uuid.uuid4()}", 2)
    assert response.status_code == 404
    assert response.headers[HEADER] == "2"
    assert response.json()["contract_version"] == 2


# --- payload rendering ---------------------------------------------------


def test_meta_announces_the_contract_in_v2_only(client):
    v1 = get(client, "/v1/meta", 1).json()
    assert "contract" not in v1 and "contract_version" not in v1
    v2 = get(client, "/v1/meta", 2).json()
    assert v2["contract"] == {
        "requested": 2,
        "served": 2,
        "latest": 2,
        "supported": [1, 2],
    }


def test_job_and_nested_scene_follow_the_requested_version(client, splat_video_path):
    created = submit(client, splat_video_path, 1, client_id=str(uuid.uuid4()))
    assert created.status_code == 201
    job = wait_ready(client, created.json()["id"], 1)
    assert job["status"] == "ready"
    assert not V2_ONLY & set(job)
    assert not V2_ONLY & set(job["scene"])

    # The same stored job re-rendered for a newer client declares v2.
    newer = get(client, f"/v1/jobs/{job['id']}", 2).json()
    assert newer["contract_version"] == 2
    assert newer["scene"]["contract_version"] == 2
    assert "first_frame_description" not in job["scene"]
    assert {k: v for k, v in newer["scene"].items()
            if k not in V2_ONLY_SCENE} == {
        k: v for k, v in job["scene"].items() if k not in V2_ONLY_SCENE
    }


def test_feed_share_and_profile_follow_the_requested_version(client, splat_video_path):
    owner = str(uuid.uuid4())
    created = submit(client, splat_video_path, 1, client_id=owner)
    job = wait_ready(client, created.json()["id"], 1)

    feed = get(client, "/v1/feed", 1).json()
    assert "contract_version" not in feed
    assert all("contract_version" not in scene for scene in feed["scenes"])

    share = client.post("/v1/shares", data={"job_id": job["id"]}).json()
    assert "contract_version" not in share
    newer_share = get(client, f"/v1/shares/{share['code']}", 2).json()
    assert newer_share["contract_version"] == 2
    assert newer_share["scene"]["contract_version"] == 2
    page = client.get(f"/{share['code']}", headers={"accept": "application/json", HEADER: "2"})
    assert page.json()["contract_version"] == 2

    tag = f"v{uuid.uuid4().hex[:8]}"
    profile = client.post("/v1/profiles", json={"tag": tag, "name": "Version"})
    assert profile.status_code == 201 and "contract_version" not in profile.json()
    newer_profile = get(client, f"/v1/profiles/{tag}", 2).json()
    assert newer_profile["contract_version"] == 2


def test_scene_lookup_follows_the_requested_version(client):
    scene_id = get(client, "/v1/scenes", 1).json()["scenes"][0]["id"]
    assert get(client, f"/v1/scenes/{scene_id}", 1).json().get("contract_version") is None
    assert get(client, f"/v1/scenes/{scene_id}", 2).json()["contract_version"] == 2
