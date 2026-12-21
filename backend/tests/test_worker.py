"""External worker lifecycle/security tests. Bytes are synthetic, not GPU evidence."""
import concurrent.futures
import hashlib
import io
import json
import stat
import time
import zipfile
from dataclasses import replace

import pytest
from fastapi.testclient import TestClient
from app.main import create_app

TOKEN = "worker-test-secret-" + "x" * 32
AUTH = {"Authorization": f"Bearer {TOKEN}"}
VIDEO = b"synthetic colour video bytes"


@pytest.fixture
def external(settings, monkeypatch):
    monkeypatch.setattr("app.worker.validate_media", lambda directory, settings: {"ok":True,"synthetic_test_only":True})
    with TestClient(create_app(replace(settings, processing_mode="external", worker_token=TOKEN))) as client:
        yield client


def submit(client, fmt="depth-video-v1"):
    response = client.post("/v1/jobs", files={"video": ("input.mp4", b"original upload bytes", "video/mp4")}, data={"format": fmt})
    assert response.status_code == 201
    return response.json()["id"]


def claim(client, formats=None):
    return client.post("/v1/worker/claim", headers=AUTH, json={"worker_id": "test", "formats": formats or ["depth-video-v1"]})


def heartbeat(client, job, token, progress=.5):
    return client.post(f"/v1/worker/jobs/{job}/heartbeat", headers=AUTH, json={"lease_token": token, "progress": progress})


def manifest():
    return dict(version=1, title="Test", fps=1, duration=1, sourceDuration=1,
                width=2,height=2,frameCount=1,source="source.mp4",depth="depth.mp4",
                depthCodec="hevc_main10_lossless",depthEncoding="uint10_luma_inverse_normalized",
                depthBits=10,depthScaling="luma/1023",colorRange="pc",metricCalibration=False,
                sourceSHA256=hashlib.sha256(VIDEO).hexdigest(),nearMeters=.025,farMeters=.18,
                referenceDistance=.4,maxOffset=.02,depthModel="synthetic-test",depthRangeLow=0,depthRangeHigh=1)


def bundle(doc=None, extra=None):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        archive.writestr("manifest.json", json.dumps(doc if doc is not None else manifest()))
        archive.writestr("source.mp4", VIDEO)
        archive.writestr("depth.mp4", b"synthetic depth")
        for name, value in (extra or {}).items():
            archive.writestr(name, value)
    return data.getvalue()


def complete(client, job, token, data=None):
    return client.post(f"/v1/worker/jobs/{job}/result", headers=AUTH,
                       data={"lease_token":token}, files={"bundle":("result.zip", data if data is not None else bundle(), "application/zip")})


def expire(client, job):
    with client.app.state.database.transaction() as con:
        con.execute("UPDATE worker_leases SET expires_at=0 WHERE job_id=?", (job,))


def test_external_lifecycle(external):
    assert external.get("/health").json()["mode"] == "external"
    assert external.get("/v1/meta").json()["mock"] is False
    job = submit(external)
    external.app.state.service.tick()
    assert external.get(f"/v1/jobs/{job}").json()["status"] == "queued"
    claimed = claim(external).json()
    token = claimed["lease_token"]
    assert claimed["job_id"] == job and claimed["attempt"] == 1
    assert claim(external).status_code == 204
    source = external.get(claimed["source"]["url"], headers={**AUTH,"X-Lease-Token": token})
    assert hashlib.sha256(source.content).hexdigest() == claimed["source"]["sha256"]
    assert source.headers["cache-control"] == "no-store"
    assert heartbeat(external,job,token).status_code == 200
    assert external.get(f"/results/{job}/manifest.json").status_code == 404
    result = complete(external,job,token)
    assert result.status_code == 200, result.text
    result = result.json()
    assert result["status"] == "ready" and result["scene"]["is_mock"] is False
    scene = result["scene"]
    assert external.get(scene["manifest_url"]).json() == manifest()
    assert external.get(scene["source_url"],headers={"Range":"bytes=0-8"}).status_code == 206
    assert external.head(scene["source_url"]).headers["content-length"] == str(len(VIDEO))
    receipt = external.get(f"/results/{job}/receipt.json").json()
    assert receipt["original_upload_sha256"] == claimed["source"]["sha256"]
    assert receipt["source_sha256"] != receipt["original_upload_sha256"]
    assert complete(external,job,token).status_code == 409
    assert heartbeat(external,job,token).status_code == 409


def test_auth_and_no_work(external, client):
    assert external.post("/v1/worker/claim",json={"worker_id":"x"}).status_code == 401
    assert external.post("/v1/worker/claim",headers={"Authorization":"Bearer wrong"},json={"worker_id":"x"}).status_code == 401
    assert claim(external).status_code == 204
    assert claim(client).status_code == 404


def test_demo_mode_simulates_progress_in_external_mode(settings):
    """NOWAY_DEMO_SECONDS makes uploads go queued -> processing -> ready."""
    from app.config import Settings

    demo = Settings(
        media_root=settings.media_root,
        state_dir=settings.state_dir,
        db_path=settings.db_path,
        upload_dir=settings.upload_dir,
        processing_mode="external",
        worker_token=TOKEN,
        demo_seconds=0.05,
    )
    with TestClient(create_app(demo)) as client:
        assert client.get("/v1/meta").json()["demo"] is True
        response = client.post(
            "/v1/jobs",
            files={"video": ("input.mp4", b"demo upload bytes", "video/mp4")},
            data={"format": "depth-video-v1"},
        )
        assert response.status_code == 201
        job_id = response.json()["id"]
        client.app.state.service.tick()
        job = client.get(f"/v1/jobs/{job_id}").json()
        assert job["status"] in {"processing", "ready"}
        for _ in range(100):
            client.app.state.service.tick()
            job = client.get(f"/v1/jobs/{job_id}").json()
            if job["status"] == "ready":
                break
            time.sleep(0.01)
        assert job["status"] == "ready" and job["progress"] == 1
        assert job["scene"] is not None and job["scene"]["is_mock"] is True


def test_expiry_requeue_stale_completion(external):
    job=submit(external)
    first=claim(external).json()
    expire(external,job)
    assert complete(external,job,first["lease_token"]).status_code == 409
    second=claim(external).json()
    assert second["job_id"] == job and second["attempt"] == 2
    assert second["lease_token"] != first["lease_token"]
    assert heartbeat(external,job,first["lease_token"]).status_code == 409
    assert complete(external,job,first["lease_token"]).status_code == 409
    assert complete(external,job,second["lease_token"]).status_code == 200


def test_failed_expired_lease_is_released(external):
    """Failing a job for its expired lease also drops the lease row."""
    job = submit(external)
    claim(external).json()
    expire(external, job)
    external.app.state.service.tick()
    assert external.get(f"/v1/jobs/{job}").json()["status"] == "failed"
    with external.app.state.database.read() as con:
        assert con.execute("SELECT COUNT(*) FROM worker_leases WHERE job_id=?", (job,)).fetchone()[0] == 0
    # A retried job starts fresh: no stale lease or attempt budget is left.
    assert external.post(f"/v1/jobs/{job}/retry").json()["status"] == "queued"


def test_cancel_queued_and_leased_job(external):
    job = submit(external)
    response = external.post(f"/v1/jobs/{job}/cancel")
    assert response.status_code == 200, response.text
    assert response.json()["status"] == "cancelled"
    # Idempotent, and the worker queue no longer hands it out.
    assert external.post(f"/v1/jobs/{job}/cancel").json()["status"] == "cancelled"
    assert claim(external).status_code == 204
    assert external.get(f"/v1/jobs/{job}").json()["status"] == "cancelled"

    job = submit(external)
    claimed = claim(external).json()
    assert claimed["job_id"] == job
    assert external.post(f"/v1/jobs/{job}/cancel").json()["status"] == "cancelled"
    # The released lease makes the worker's next calls fail instead of publishing.
    assert heartbeat(external, job, claimed["lease_token"]).status_code == 409
    assert complete(external, job, claimed["lease_token"]).status_code == 409
    assert external.get(f"/v1/jobs/{job}").json()["status"] == "cancelled"


def test_cancel_ready_job_conflicts_and_unknown_is_404(external):
    job = submit(external)
    claimed = claim(external).json()
    assert complete(external, job, claimed["lease_token"]).status_code == 200
    assert external.post(f"/v1/jobs/{job}/cancel").status_code == 409
    assert external.post(f"/v1/jobs/{'0'*8}-0000-0000-0000-{'0'*12}/cancel").status_code == 404


def test_demo_job_without_sample_is_not_ready(settings):
    """A ready job must always open in the app, so a missing sample never publishes."""
    from app.config import Settings

    demo = Settings(
        media_root=settings.media_root,
        state_dir=settings.state_dir,
        db_path=settings.db_path,
        upload_dir=settings.upload_dir,
        processing_mode="external",
        worker_token=TOKEN,
        demo_seconds=0.05,
    )
    with TestClient(create_app(demo)) as client:
        response = client.post(
            "/v1/jobs",
            files={"video": ("input.mp4", b"demo upload bytes", "video/mp4")},
            data={"format": "depth-video-v1"},
        )
        job_id = response.json()["id"]
        # Simulate a catalog that lost the sample after the job was queued.
        with client.app.state.database.transaction() as con:
            con.execute("UPDATE jobs SET sample_id = 'missing' WHERE id = ?", (job_id,))
        for _ in range(20):
            client.app.state.service.tick()
        job = client.get(f"/v1/jobs/{job_id}").json()
        assert job["status"] != "ready"


def test_atomic_claim(external):
    job=submit(external)
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        responses=list(pool.map(lambda _:claim(external),range(4)))
    assert sorted(r.status_code for r in responses)==[200,204,204,204]
    assert next(r.json()["job_id"] for r in responses if r.status_code==200)==job


@pytest.mark.parametrize("name",["../evil","/evil","sub/evil","\\evil",".hidden","a..b"])
def test_unsafe_zip(external,name):
    job=submit(external); token=claim(external).json()["lease_token"]
    response=complete(external,job,token,bundle(extra={name:b"bad"}))
    assert response.status_code == 400
    assert external.get(f"/v1/jobs/{job}").json()["status"]=="processing"
    assert not (external.app.state.settings.result_dir/job).exists()


def test_symlink_duplicate_and_bad_zip(external):
    job=submit(external); token=claim(external).json()["lease_token"]
    data=io.BytesIO()
    with zipfile.ZipFile(data,"w") as archive:
        item=zipfile.ZipInfo("link");item.create_system=3;item.external_attr=(stat.S_IFLNK|0o777)<<16
        archive.writestr(item,"/etc/passwd")
    assert complete(external,job,token,data.getvalue()).status_code==400
    data=io.BytesIO()
    with zipfile.ZipFile(data,"w") as archive:
        archive.writestr("same",b"1");archive.writestr("same",b"2")
    assert complete(external,job,token,data.getvalue()).status_code==400
    assert complete(external,job,token,b"not zip").status_code==400


def test_size_and_file_limits(external):
    job=submit(external);token=claim(external).json()["lease_token"]
    settings=external.app.state.settings
    external.app.state.settings=replace(settings,max_result_bytes=200)
    assert complete(external,job,token).status_code==413
    external.app.state.settings=replace(settings,max_result_files=2)
    assert complete(external,job,token).status_code==413
    data=io.BytesIO()
    with zipfile.ZipFile(data,"w",compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr("huge", b"x"*10000)
    external.app.state.settings=replace(settings,max_result_bytes=1000)
    assert len(data.getvalue())<1000
    assert complete(external,job,token,data.getvalue()).status_code==413


@pytest.mark.parametrize("change",[{"version":2},{"sourceSHA256":"0"*64},{"depth":"manifest.json"},
    {"depth":"source.mp4"},{"source":"https://bad/video.mp4"},{"fps":float("nan")},
    {"foregroundAlpha":"alpha.mp4"},{"metricCalibration":True},{"frameCount":100},
    {"depthEncoding":"wrong"},{"title":None}])
def test_invalid_manifest(external,change):
    job=submit(external);token=claim(external).json()["lease_token"]
    doc=manifest();doc.update(change)
    assert complete(external,job,token,bundle(doc)).status_code==400
    assert external.get(f"/v1/jobs/{job}").json()["scene"] is None


def test_fail_redacts_secrets(external):
    job=submit(external); token=claim(external).json()["lease_token"]
    response=external.post(f"/v1/worker/jobs/{job}/fail",headers=AUTH,
                           json={"lease_token":token,"error":f"problem {token} {TOKEN}"})
    assert response.json()["status"]=="failed" and response.json()["scene"] is None
    assert token not in response.text and TOKEN not in response.text
    assert complete(external,job,token).status_code==409


def test_progress_bounded_and_monotonic(external):
    job=submit(external);token=claim(external).json()["lease_token"]
    assert heartbeat(external,job,token,.8).status_code==200
    assert heartbeat(external,job,token,.2).status_code==200
    assert external.get(f"/v1/jobs/{job}").json()["progress"]==.8
    assert heartbeat(external,job,token,1).status_code==422


def test_restart_persists_lease_and_result(external):
    job=submit(external);token=claim(external).json()["lease_token"]
    with TestClient(create_app(external.app.state.settings)) as restarted:
        assert claim(restarted).status_code==204
        assert complete(restarted,job,token).status_code==200
    with TestClient(create_app(external.app.state.settings)) as restarted:
        scene=restarted.get(f"/v1/jobs/{job}").json()["scene"]
        assert scene["is_mock"] is False
        assert restarted.get(scene["manifest_url"]).status_code==200


def test_external_config_requires_secret(settings):
    with pytest.raises(ValueError):
        replace(settings,processing_mode="external")


def test_decoded_validation_rejection_never_ready(external,monkeypatch):
    from fastapi import HTTPException
    def invalid(*args):
        raise HTTPException(422,"Decoded media validation failed")
    monkeypatch.setattr("app.worker.validate_media",invalid)
    job=submit(external);token=claim(external).json()["lease_token"]
    assert complete(external,job,token).status_code==422
    assert external.get(f"/v1/jobs/{job}").json()["scene"] is None
    assert external.get(f"/results/{job}/manifest.json").status_code==404


def test_real_gate_rejects_synthetic_media(settings,tmp_path):
    from app.worker import validate_media
    from fastapi import HTTPException
    with zipfile.ZipFile(io.BytesIO(bundle())) as archive:
        archive.extractall(tmp_path)
    with pytest.raises(HTTPException) as exc:
        validate_media(tmp_path,settings)
    assert exc.value.status_code==422


def test_validation_timeout_kills_process_group(settings,tmp_path,monkeypatch):
    from app.worker import validate_media
    from fastapi import HTTPException
    import subprocess
    killed=[]
    class Process:
        pid=987654321
        def wait(self,timeout=None):
            if timeout is not None:
                raise subprocess.TimeoutExpired("test",timeout)
            return -9
    monkeypatch.setattr("app.worker.subprocess.Popen",lambda *args,**kwargs:Process())
    monkeypatch.setattr("app.worker.os.killpg",lambda pid,sig:killed.append(pid))
    with pytest.raises(HTTPException) as exc:
        validate_media(tmp_path,settings)
    assert exc.value.status_code==422 and killed==[987654321]


def test_preview_cors(external):
    response=external.options("/results/anything/manifest.json",headers={
        "Origin":"http://127.0.0.1:8766","Access-Control-Request-Method":"GET",
        "Access-Control-Request-Headers":"Range"})
    assert response.status_code==200
    assert response.headers["access-control-allow-origin"]=="http://127.0.0.1:8766"
    assert external.get("/health",headers={"Origin":"https://untrusted.example"}).headers.get("access-control-allow-origin") is None


def test_pipeline_defaults_and_research_metadata(external):
    depth=submit(external)
    job=external.get(f"/v1/jobs/{depth}").json()
    assert job["pipeline"]=="vda-depth-v1" and job["research_only"] is False
    splat=submit(external,"splat-video-v1")
    claim_response=claim(external,["splat-video-v1"]).json()
    assert claim_response["job_id"]==splat
    assert claim_response["pipeline"]=="sharp-splat-v1" and claim_response["research_only"] is True
    profiles=external.get("/v1/meta").json()["pipelines"]
    # mp4-passthrough-v1 is a registered pipeline but its format is only
    # enabled by an explicit capture setting, so it is not advertised here.
    assert {p["id"] for p in profiles}=={"vda-depth-v1","dav2-depth-v1","sharp-splat-v1","mp4-passthrough-v1"}
    assert external.get("/v1/meta").json()["formats"]==["splat-video-v1","depth-video-v1"]
    assert "capture_format" not in external.get("/v1/meta").json()


def test_pipeline_capabilities_and_idempotency(external):
    import uuid
    client_id=str(uuid.uuid4())
    def upload(pipeline):
        return external.post("/v1/jobs", files={"video":("source.mp4",b"bytes","video/mp4")},
                             data={"format":"depth-video-v1","pipeline":pipeline,"client_id":client_id})
    first=upload("dav2-depth-v1")
    assert first.status_code==201
    assert upload("dav2-depth-v1").status_code==200
    assert upload("vda-depth-v1").status_code==409
    assert claim(external).status_code==204
    response=external.post("/v1/worker/claim",headers=AUTH,json={"worker_id":"dav2","formats":["depth-video-v1"],"pipelines":["dav2-depth-v1"]})
    assert response.status_code==200 and response.json()["job_id"]==first.json()["id"]
    assert response.json()["pipeline"]=="dav2-depth-v1"


@pytest.mark.parametrize("fmt,pipeline",[("depth-video-v1","sharp-splat-v1"),("splat-video-v1","vda-depth-v1"),("depth-video-v1","unknown")])
def test_invalid_pipeline(external,fmt,pipeline):
    assert external.post("/v1/jobs",files={"video":("source.mp4",b"bytes","video/mp4")},data={"format":fmt,"pipeline":pipeline}).status_code==422
    assert external.post("/v1/worker/claim",headers=AUTH,json={"worker_id":"test","formats":[fmt],"pipelines":[pipeline]}).status_code==422


def test_pipeline_migration_backfills_defaults(settings):
    from app.db import Database
    db=Database(settings.db_path); db.initialize()
    with db.transaction() as con:
        con.execute("INSERT INTO jobs(id,format,pipeline,status,created_at,updated_at) VALUES('old','depth-video-v1','','queued','2026-01-01','2026-01-01')")
    db.initialize()
    with db.read() as con:
        assert con.execute("SELECT pipeline FROM jobs WHERE id='old'").fetchone()[0]=="vda-depth-v1"
