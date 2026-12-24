"""Synthetic queue and ASGI boundary only; no real account/provider/media."""
import asyncio
import importlib.util
import json
import os
from pathlib import Path
import shlex
import sqlite3
import subprocess
import sys
from types import SimpleNamespace
from unittest.mock import Mock

import pytest
from fastapi.testclient import TestClient
from app.config import Settings
from app.db import Database
from app.main import create_app
from app.maintenance import MaintenanceAdmission
from app import dispatcher,main
from colab import cli_worker


def fixture_settings(tmp_path, **kw):
    args=dict(state_dir=tmp_path,db_path=tmp_path/"queue.sqlite3",
              upload_dir=tmp_path/"never-upload",media_root=tmp_path/"never-media",
              web_root=tmp_path/"never-web",processing_mode="external",
              worker_token="SYNTHETIC-NOT-REAL-"+("x"*32),demo_seconds=0,
              maintenance_hold=True)
    args.update(kw)
    return Settings(**args)


def fill_db(path, legacy=False):
    db=Database(path)
    db.initialize()
    with db.transaction() as con:
        for i in range(4):
            id=f"fixture-{i}"
            con.execute("""INSERT INTO jobs
              (id,format,pipeline,status,owner,client_id,created_at,updated_at)
              VALUES(?,?,?,?,?,?,?,?)""", (id,"mp4-v1","mp4-passthrough-v1","queued",
                f"synthetic-owner-{i}",f"synthetic-client-{i}","2026-01-01","2026-01-01"))
            con.execute("INSERT INTO uploads VALUES(?,?,?,?,?,?,?)",
                        (id,"never.mp4","video/mp4",1,"0"*64,"/fictional-no-file","2026-01-01"))
        if legacy:
            con.execute("DROP INDEX jobs_dispatch_reservation_id")
            for name in ("dispatch_claimed_generation","dispatch_reservation_id","dispatch_generation"):
                con.execute(f"ALTER TABLE jobs DROP COLUMN {name}")


def snapshot(path):
    with sqlite3.connect(path) as con:
        columns=[r[1] for r in con.execute("PRAGMA table_info(jobs)") if not r[1].startswith("dispatch_generation") and r[1] not in {"dispatch_reservation_id","dispatch_claimed_generation"}]
        return (con.execute("SELECT "+",".join(columns)+" FROM jobs ORDER BY id").fetchall(),
                con.execute("SELECT * FROM uploads ORDER BY job_id").fetchall(),
                con.execute("SELECT * FROM worker_leases").fetchall(),
                con.execute("SELECT * FROM worker_results").fetchall())


@pytest.mark.parametrize("legacy", [True,False])
def test_hold_all_paths_and_startup(tmp_path, monkeypatch, legacy):
    settings=fixture_settings(tmp_path,admin_token="synthetic-admin")
    fill_db(settings.db_path,legacy=legacy)
    before=snapshot(settings.db_path)
    forbidden=Mock(side_effect=AssertionError("unexpected normal startup/worker path"))
    monkeypatch.setattr(Settings,"prepare_directories",forbidden)
    monkeypatch.setattr(main,"seed_demo_users",forbidden)
    monkeypatch.setattr(main,"JobService",forbidden)
    monkeypatch.setattr(main,"ProfileService",forbidden)
    monkeypatch.setattr(main,"SampleCatalog",forbidden)
    monkeypatch.setattr(Database,"_cleanup",forbidden)
    app=create_app(settings)
    with TestClient(app) as client:
        assert client.get("/health").status_code==200
        meta=client.get("/v1/meta")
        assert meta.status_code==200 and meta.headers["x-noway-maintenance"]=="1"
        assert meta.headers["cache-control"]=="no-store"
        old_payload={"formats":["mp4-v1"],"pipelines":["mp4-passthrough-v1"],"worker_id":"fake"}
        new_payload={**old_payload,"job_id":"fixture-0","dispatch_generation":1,"dispatch_reservation_id":"a"*32}
        # The old/new client payload and bearer are inert synthetic values.
        for body in (old_payload,new_payload):
            r=client.post("/v1/worker/claim",json=body,headers={"Authorization":"Bearer "+settings.worker_token})
            assert r.status_code==503 and r.headers["cache-control"]=="no-store"
        for path,method in [
            ("/v1/jobs","POST"),("/v1/jobs","GET"),("/v1/jobs/fixture-0","GET"),
            ("/v1/jobs/fixture-0/cancel","POST"),("/v1/jobs/fixture-0/retry","POST"),
            ("/v1/jobs/fixture-0","DELETE"),("/v1/jobs/fixture-0/restore","POST"),
            ("/v1/worker/jobs/fixture-0/source","GET"),
            ("/v1/worker/jobs/fixture-0/result","POST"),
            ("/v1/worker/jobs/fixture-0/fail","POST"),
            ("/v1/worker/jobs/fixture-0/heartbeat","POST"),
            ("/results/fixture-0/source.mp4","GET"),("/media/fake/fake/fake","HEAD"),
            ("/v1/profiles","POST"),("/v1/shares","POST"),("/v1/shares/fake","DELETE"),
            ("/v1/feed","GET"),("/abc","GET"),("/admin/colab-runners","GET"),
            ("/openapi.json","GET"),("/docs","GET"),("/health/","GET"),
            ("/%68ealth","GET"),("/v1/jobs","OPTIONS"),("/unknown","PATCH"),
        ]:
            r=client.request(method,path,headers={"Origin":"http://localhost:8766","Access-Control-Request-Method":"POST"})
            assert r.status_code==503,(method,path,r.status_code)
            assert r.headers["retry-after"]=="60"
        with pytest.raises(Exception):
            with client.websocket_connect("/admin/unknown"): pass
    forbidden.assert_not_called()
    assert snapshot(settings.db_path)==before
    with sqlite3.connect(settings.db_path) as con:
        assert con.execute("SELECT COUNT(*) FROM jobs WHERE dispatch_generation!=0 OR dispatch_reservation_id IS NOT NULL OR dispatch_claimed_generation IS NOT NULL").fetchone()[0]==0
        assert con.execute("PRAGMA integrity_check").fetchone()[0]=="ok"
    assert not settings.upload_dir.exists() and not settings.media_root.exists()


@pytest.mark.parametrize("variant",["processing","lease","unknown-column","blank-pipeline","missing-db"])
def test_hold_gate_no_partial_migration(tmp_path,variant):
    settings=fixture_settings(tmp_path)
    if variant!="missing-db":
        fill_db(settings.db_path,legacy=True)
        with sqlite3.connect(settings.db_path) as con:
            if variant=="processing": con.execute("UPDATE jobs SET status='processing' WHERE id='fixture-0'")
            elif variant=="lease": con.execute("INSERT INTO worker_leases VALUES(?,?,?,?,?)",("fixture-0","fake-hash","fixture-worker",9999999999,1))
            elif variant=="unknown-column": con.execute("ALTER TABLE jobs ADD COLUMN foreign_role TEXT")
            elif variant=="blank-pipeline": con.execute("UPDATE jobs SET pipeline='' WHERE id='fixture-0'")
        before=snapshot(settings.db_path)
    with pytest.raises(sqlite3.DatabaseError,match="Maintenance"):
        with TestClient(create_app(settings)): pass
    if variant=="missing-db": assert not settings.db_path.exists()
    else:
        assert snapshot(settings.db_path)==before
        with sqlite3.connect(settings.db_path) as con:
            assert "dispatch_generation" not in {r[1] for r in con.execute("PRAGMA table_info(jobs)")}


@pytest.mark.parametrize("value",["","true","false","yes","2"," 1"])
def test_bad_flag_fails_before_startup(value):
    with pytest.raises(ValueError,match="NOWAY_MAINTENANCE_HOLD"):
        Settings.from_env({"NOWAY_MAINTENANCE_HOLD":value})
def test_default_and_explicit_flag():
    assert not Settings.from_env({}).maintenance_hold
    assert not Settings.from_env({"NOWAY_MAINTENANCE_HOLD":"0"}).maintenance_hold
    assert Settings.from_env({"NOWAY_MAINTENANCE_HOLD":"1"}).maintenance_hold


def test_no_body_or_handler_even_for_encoded_alias():
    async def run():
        forbidden=Mock(side_effect=AssertionError("body received or handler called"))
        sent=[]
        async def send(m): sent.append(m)
        guard=MaintenanceAdmission(forbidden)
        for scope in [
            {"type":"http","method":"GET","path":"/health","raw_path":b"/%68ealth"},
            {"type":"http","method":"GET","path":"/health"},
            {"type":"http","method":"POST","path":"/v1/jobs","raw_path":b"/v1/jobs"},
        ]:
            sent.clear();await guard(scope,forbidden,send)
            assert sent[0]["status"]==503
        forbidden.assert_not_called()
    asyncio.run(run())


@pytest.mark.parametrize("value",["1","invalid",""])
def test_hold_dispatch_cli_and_shell(tmp_path,monkeypatch,value):
    monkeypatch.setenv("NOWAY_MAINTENANCE_HOLD",value)
    forbidden=Mock(side_effect=AssertionError("unexpected DB/process/credential access"))
    monkeypatch.setattr(dispatcher,"Database",forbidden)
    monkeypatch.setattr(dispatcher.subprocess,"Popen",forbidden)
    monkeypatch.setattr(cli_worker.requests,"Session",forbidden)
    with pytest.raises((SystemExit,ValueError)): dispatcher.main()
    with pytest.raises(RuntimeError,match="disabled"): cli_worker.claim_one(SimpleNamespace())
    monkeypatch.setattr(sys,"argv",["cli_worker","--token-file","/fictional-never-read",
                                    "--expected-job-id","fixture-0","--allocate","--reset-request"])
    with pytest.raises(RuntimeError,match="disabled"): cli_worker.main()
    forbidden.assert_not_called()
    # Restore Popen for shell AST command check, but never execute normal Docker.
    monkeypatch.undo()
    shell=Path(__file__).resolve().parents[1]/"deploy"/"noway-dispatch-run.sh"
    env={"PATH":"/usr/bin:/bin","NOWAY_MAINTENANCE_HOLD":value,
         "NOWAY_DISPATCH_WORKDIR":str(tmp_path/"no-workdir")}
    r=subprocess.run(["/bin/sh",str(shell)],env=env,capture_output=True)
    assert r.returncode==(0 if value=="1" else 78)
    # Check exact shell operand in protected systemd stop-post branch only.
    unit=shell.with_name("noway-dispatch.service").read_text()
    line=next(l for l in unit.splitlines() if l.startswith("ExecStopPost="))
    cmd=shlex.split(line.split("=",1)[1]);assert cmd[:2]==["-:/bin/sh","-c"]
    r=subprocess.run(["/bin/sh","-c",cmd[2]],env=env,capture_output=True)
    assert r.returncode==0 and not r.stdout and not r.stderr
