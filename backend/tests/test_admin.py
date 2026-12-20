"""SQLAdmin console tests over the real worker lease tables."""
import json
import time
from dataclasses import replace

from fastapi.testclient import TestClient
from app.main import create_app
from app.admin_colab_status import ref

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
        assert ref(ADMIN, "worker", "colab-cli-bounded") in body
        assert ref(ADMIN, "job", job_id) in body
        assert "colab-cli-bounded" not in body
        assert job_id not in body
        assert '>1</div><div class="pool-kicker">Live backend leases' in body
        assert "No Colab CLI status feed connected" in body
        assert "token_hash" not in body


def test_admin_marks_expired_lease(settings, monkeypatch):
    with TestClient(_app(settings, monkeypatch)) as client:
        job_id, _ = _lease(client)
        with client.app.state.database.transaction() as con:
            con.execute("UPDATE worker_leases SET expires_at=? WHERE job_id=?", (time.time() - 60, job_id))
        _login(client)
        body = client.get("/admin/colab-runners").text
        assert ">Expired</span>" in body
        assert '>0</div><div class="pool-kicker">Live backend leases' in body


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



def test_colab_status_distinguishes_verified_zero_from_stale(settings, monkeypatch):
    with TestClient(_app(settings, monkeypatch)) as client:
        job_id, lease_token = _lease(client)
        labels = {"ref": "0123456789abcdef", "label": "p\u2022\u2022\u2022@e\u2022\u2022\u2022",
                  "auth": "verified", "plan": "pro", "active_vms": 0, "gpu": None}
        doc = {"version": 1, "observed_at": time.time(), "accounts": [labels], "active_vms": 0}
        snapshot = settings.state_dir / "colab-status-v1.json"
        snapshot.write_text(json.dumps(doc))
        _login(client)

        body = client.get("/admin/colab-runners").text
        assert labels["label"] in body and ">Verified</span>" in body
        assert '>0</div><div class="pool-kicker">Active Colab VMs' in body
        assert '>1</div><div class="pool-kicker">Live backend leases' in body
        assert lease_token not in body and job_id not in body

        doc["observed_at"] -= 181
        snapshot.write_text(json.dumps(doc))
        body = client.get("/admin/colab-runners").text
        assert "CLI snapshot is stale" in body and labels["label"] not in body
        assert '>1</div><div class="pool-kicker">Live backend leases' in body

        doc["observed_at"] = time.time()
        labels["label"] = "person@example.test"
        snapshot.write_text(json.dumps(doc))
        body = client.get("/admin/colab-runners").text
        assert "CLI telemetry unavailable" in body and labels["label"] not in body


def test_colab_status_never_reports_legacy_estimate_as_inference(settings, monkeypatch):
    with TestClient(_app(settings, monkeypatch)) as client:
        job_id, _ = _lease(client)
        with client.app.state.database.transaction() as con:
            con.execute("UPDATE jobs SET status=?, progress=? WHERE id=?", ("processing", .75, job_id))
        _login(client)
        body = client.get("/admin/colab-runners").text
        assert ref(ADMIN, "job", job_id) in body
        assert "75%" not in body and "<progress" not in body
