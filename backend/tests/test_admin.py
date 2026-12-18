"""SQLAdmin console tests over the real worker lease tables."""
import time
from dataclasses import replace

from fastapi.testclient import TestClient
from app.main import create_app

ADMIN = "admin-test-secret-" + "y" * 32
WORKER = "worker-test-secret-" + "x" * 32


def _app(settings, monkeypatch):
    monkeypatch.setattr("app.worker.validate_media", lambda directory, settings: {"ok": True, "synthetic_test_only": True})
    return create_app(replace(settings, processing_mode="external", worker_token=WORKER, admin_token=ADMIN))


def _lease(client):
    job = client.post("/v1/jobs", files={"video": ("input.mp4", b"bytes", "video/mp4")}, data={"format": "depth-video-v1"})
    assert job.status_code == 201
    claimed = client.post(
        "/v1/worker/claim",
        headers={"Authorization": f"Bearer {WORKER}"},
        json={"worker_id": "colab-cli-bounded", "formats": ["depth-video-v1"]},
    )
    assert claimed.status_code == 200
    return job.json()["id"], claimed.json()["lease_token"]


def _login(client):
    return client.post(
        "/admin/login", data={"username": "admin", "password": ADMIN}, follow_redirects=False
    )


def test_admin_disabled_without_token(settings):
    with TestClient(create_app(settings)) as client:
        assert client.get("/admin/colab-runners").status_code == 404


def test_admin_requires_login(settings, monkeypatch):
    with TestClient(_app(settings, monkeypatch)) as client:
        response = client.get("/admin/colab-runners", follow_redirects=False)
        assert response.status_code == 302
        assert response.headers["location"].endswith("/admin/login")


def test_admin_lists_live_colab_runner(settings, monkeypatch):
    with TestClient(_app(settings, monkeypatch)) as client:
        job_id, _ = _lease(client)
        _login(client)
        page = client.get("/admin/colab-runners")
        assert page.status_code == 200
        assert page.headers["cache-control"] == "no-store"
        body = page.text
        assert "colab-cli-bounded" in body
        assert job_id in body
        assert "1 live lease(s)" in body
        assert "token_hash" not in body

        filtered = client.get("/admin/colab-runners?worker=other-runner")
        assert "other-runner" not in filtered.text
        assert job_id not in filtered.text


def test_admin_marks_expired_lease(settings, monkeypatch):
    with TestClient(_app(settings, monkeypatch)) as client:
        job_id, _ = _lease(client)
        with client.app.state.database.transaction() as con:
            con.execute("UPDATE worker_leases SET expires_at=? WHERE job_id=?", (time.time() - 60, job_id))
        _login(client)
        body = client.get("/admin/colab-runners").text
        assert "expired" in body
        assert "0 live lease(s)" in body


def test_admin_exposes_every_table(settings, monkeypatch):
    with TestClient(_app(settings, monkeypatch)) as client:
        job_id, _ = _lease(client)
        _login(client)
        index = client.get("/admin/").text
        for label in ("Jobs", "Uploads", "Worker leases", "Worker results", "Shares", "Profiles", "Colab runners"):
            assert label in index
        jobs = client.get("/admin/jobs/list")
        assert jobs.status_code == 200
        assert job_id in jobs.text
        # Read-only: the console offers no create/edit/delete for tables.
        assert client.get("/admin/jobs/create").status_code in (403, 404)


def test_admin_tables_are_read_only(settings, monkeypatch):
    with TestClient(_app(settings, monkeypatch)) as client:
        _login(client)
        views = [view for view in client.app.state.admin.views if view.is_model]
        assert len(views) == 6
        assert all(not view.can_create and not view.can_edit and not view.can_delete for view in views)
