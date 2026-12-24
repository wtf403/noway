"""Actual existing worker claim HTTP handler backed by synthetic SQLite only."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from types import SimpleNamespace
import json
import sys
import threading
import time

import pytest
from fastapi import FastAPI
from fastapi.testclient import TestClient

from app.db import Database
from app.dispatcher import (Capability, Controller, Policy, Reservation, capabilities_from_env,
                            recover_expired_leases, record_launch_failure, reserve)
from app import worker

FMT, PIPE = "depth-video-v1", "vda-depth-v1"
AUTH = {"Authorization": "Bearer fixture-not-a-real-worker-credential"}
CAP = Capability(FMT, PIPE, ("synthetic-not-executed", "{job_id}"))
POLICY = Policy(max_attempts=5, backoff_seconds=0, reservation_seconds=60)
NOW = "2026-12-21T00:00:00Z"

@pytest.fixture
def db(tmp_path):
    d=Database(tmp_path/"metadata.sqlite3")
    d.initialize()
    return d

@pytest.fixture
def app(db, monkeypatch):
    # No real app factory/auth data/media/processing, actual authenticated
    # worker claim route included in a tiny ASGI test app.
    monkeypatch.setattr(worker.secrets,"token_urlsafe",lambda _: "fixture-not-a-real-lease-token")
    a=FastAPI()
    a.state.database=db
    a.state.settings=SimpleNamespace(processing_mode="external", worker_token=AUTH["Authorization"].split(" ",1)[1],
                                    lease_seconds=60, enabled_formats=[FMT,"mp4-v1"])
    a.include_router(worker.router)
    return a

def queue(db,jid,**kw):
    fmt=kw.pop("format",FMT);pipe=kw.pop("pipeline",PIPE)
    with db.transaction() as c:
        c.execute("INSERT INTO jobs(id,format,pipeline,status,created_at,updated_at) VALUES(?,?,?,'queued',?,?)",(jid,fmt,pipe,NOW,NOW))
        c.execute("INSERT INTO uploads(job_id,filename,content_type,size,sha256,path,created_at) VALUES(?,?,?,?,?,?,?)",
                  (jid,"fixture.mp4","video/mp4",4,"0"*64,"/unopened/fixture",NOW))
        for col,value in kw.items(): c.execute(f"UPDATE jobs SET {col}=? WHERE id=?",(value,jid))
    return jid

def snap(db):
    with db.read() as c:
        return [list(map(tuple,c.execute(f"SELECT * FROM {table} ORDER BY 1"))) for table in ("jobs","worker_leases","worker_results")]

def held(db,jid,now=None, cap=CAP):
    return Reservation.from_job(reserve(db,POLICY,[cap],job_id=jid,active=set(),now=now)[0])

def claim(app,jid=None,identity=None,**extra):
    body=dict(worker_id="fixture-worker",formats=[FMT],pipelines=[PIPE])
    if jid is not None: body["job_id"]=jid
    if identity is not None: body.update(dispatch_generation=identity.generation,dispatch_reservation_id=identity.reservation_id)
    body.update(extra)
    with TestClient(app) as client: return client.post("/v1/worker/claim",headers=AUTH,json=body)

def test_stale_wrong_or_unbound_cannot_claim_reserved_row(db,app):
    jid=queue(db,"fixture-reserved")
    old=held(db,jid,now=100);new=held(db,jid,now=161)
    assert old.generation==1 and new.generation==2
    before=snap(db)
    for identity in (None, old, Reservation(jid,new.generation,old.reservation_id),Reservation(jid,old.generation,new.reservation_id)):
        assert claim(app,jid,identity).status_code==204
        assert snap(db)==before
    assert claim(app).status_code==204
    assert snap(db)==before
    r=claim(app,jid,new)
    assert r.status_code==200
    assert r.json()["dispatch_generation"]==new.generation
    assert r.json()["dispatch_reservation_id"]==new.reservation_id
    with db.read() as c:
        assert c.execute("SELECT dispatch_claimed_generation FROM jobs WHERE id=?",(jid,)).fetchone()[0]==new.generation
    after=snap(db)
    assert claim(app,jid,new).status_code==204
    assert snap(db)==after

def test_expired_lease_requires_new_generation(db,app):
    jid=queue(db,"fixture-expiry")
    first=held(db,jid,now=100)
    assert claim(app,jid,first).status_code==200
    with db.transaction() as c: c.execute("UPDATE worker_leases SET expires_at=0 WHERE job_id=?",(jid,))
    assert recover_expired_leases(db,POLICY,now=200)==1
    old=snap(db)
    assert claim(app,jid,first).status_code==204
    assert claim(app,jid).status_code==204
    assert snap(db)==old
    second=held(db,jid,now=201)
    assert second.generation==2
    assert claim(app,jid,second).status_code==200

def test_bound_mismatch_never_requeues_unrelated_legacy_lease(db,app):
    other=queue(db,"fixture-other")
    assert claim(app,other).status_code==200
    with db.transaction() as c: c.execute("UPDATE worker_leases SET expires_at=0 WHERE job_id=?",(other,))
    jid=queue(db,"fixture-target")
    identity=held(db,jid,now=100)
    before=snap(db)
    assert claim(app,jid,Reservation(jid,99,identity.reservation_id)).status_code==204
    assert snap(db)==before

def test_legacy_fifo_only_truly_unreserved_rows(db,app):
    marked=queue(db,"fixture-marked",dispatch_requested=1)
    ambiguous=queue(db,"fixture-ambiguous",attempts=1)
    jid=queue(db,"fixture-legacy")
    r=claim(app)
    assert r.status_code==200 and r.json()["job_id"]==jid and "dispatch_generation" not in r.json()
    with db.transaction() as c: c.execute("UPDATE worker_leases SET expires_at=0 WHERE job_id=?",(jid,))
    r=claim(app,jid)
    assert r.status_code==200 and r.json()["attempt"]==2
    assert claim(app,marked).status_code==204 and claim(app,ambiguous).status_code==204

@pytest.mark.parametrize("extra",[
    {"dispatch_generation":1}, {"dispatch_reservation_id":"a"*32},
    {"dispatch_generation":"1","dispatch_reservation_id":"a"*32},
    {"dispatch_generation":True,"dispatch_reservation_id":"a"*32},
    {"dispatch_generation":0,"dispatch_reservation_id":"a"*32},
    {"dispatch_generation":1,"dispatch_reservation_id":"x"*32},
])
def test_invalid_identity_422_no_mutation(db,app,extra):
    jid=queue(db,"fixture-invalid")
    before=snap(db)
    assert claim(app,jid,**extra).status_code==422
    assert snap(db)==before

def test_explicit_pair_requires_job_and_auth(db,app):
    jid=queue(db,"fixture-auth")
    ident=held(db,jid,now=100)
    before=snap(db)
    assert claim(app,None,ident).status_code==422
    with TestClient(app) as c:
        assert c.post("/v1/worker/claim",json={"worker_id":"fixture","job_id":jid,"dispatch_generation":ident.generation,
                                             "dispatch_reservation_id":ident.reservation_id}).status_code==401
    assert snap(db)==before

def test_two_bound_claims_only_one_consumed(db,app):
    jid=queue(db,"fixture-race");ident=held(db,jid,now=100)
    barrier=threading.Barrier(2)
    def go(_):barrier.wait(timeout=3);return claim(app,jid,ident).status_code
    with ThreadPoolExecutor(2) as pool: assert sorted(pool.map(go,range(2)))==[200,204]
    with db.read() as c:
        assert c.execute("SELECT COUNT(*) FROM worker_leases").fetchone()[0]==1
        assert c.execute("SELECT dispatch_claimed_generation FROM jobs").fetchone()[0]==ident.generation

def test_revoked_identity_no_legacy_downgrade(db,app):
    jid=queue(db,"fixture-revoked");ident=held(db,jid,now=100)
    assert record_launch_failure(db,ident,POLICY,"fixture",now=101)
    before=snap(db)
    assert claim(app,jid,ident).status_code==204
    assert claim(app,jid).status_code==204
    assert snap(db)==before

def test_bound_mp4_explicit_and_capability(db,app):
    fmt,pipe="mp4-v1","mp4-passthrough-v1"
    jid=queue(db,"fixture-mp4",format=fmt,pipeline=pipe)
    ident=held(db,jid,now=100,cap=Capability(fmt,pipe,("synthetic-not-executed",)))
    assert claim(app,jid,ident).status_code==204
    assert claim(app,jid,ident,formats=[fmt],pipelines=[pipe]).status_code==200

def test_dispatch_template_substitution_and_required_config(db,tmp_path,monkeypatch):
    command=["docker","exec","fixture-container","worker","--expected-job-id","{job_id}",
             "--dispatch-generation","{dispatch_generation}","--dispatch-reservation-id","{dispatch_reservation_id}"]
    cap=capabilities_from_env(json.dumps([{"format":FMT,"pipeline":PIPE,"command":command}]))[0]
    for invalid in [command[:-2],command[:-2]+["--dispatch-reservation-id","{{dispatch_reservation_id}}"]]:
        with pytest.raises(ValueError): capabilities_from_env(json.dumps([{"format":FMT,"pipeline":PIPE,"command":invalid}]))
    jid=queue(db,"fixture-launch")
    job,_=reserve(db,POLICY,[cap],job_id=jid,active=set(),now=100)
    captured=[]
    def fake_process(argv,**kw):
        captured.append(argv)
        return SimpleNamespace(pid=123,poll=lambda:None)
    from app import dispatcher
    monkeypatch.setattr(dispatcher.subprocess,"Popen",fake_process)
    Controller(db,POLICY,[cap],tmp_path,env={})._launch(job,cap)
    assert captured==[command[:-5]+[jid,"--dispatch-generation",str(job["dispatch_generation"]),
                                  "--dispatch-reservation-id",job["dispatch_reservation_id"]]]

@pytest.mark.parametrize("receipt,ok",[
    ({"job_id":"fixture-job","dispatch_generation":3,"dispatch_reservation_id":"a"*32},True),
    ({"job_id":"fixture-job"},False),
    ({"job_id":"fixture-job","dispatch_generation":2,"dispatch_reservation_id":"a"*32},False),
    ({"job_id":"fixture-job","dispatch_generation":3,"dispatch_reservation_id":"b"*32},False),
    ({"job_id":"fixture-job","dispatch_generation":"3","dispatch_reservation_id":"a"*32},False),
])
def test_actual_cli_claim_requires_exact_server_echo(tmp_path,monkeypatch,receipt,ok):
    from colab import cli_worker
    path=tmp_path/"fixture-token";path.write_text("synthetic-not-real")
    calls=[]
    class Session:
        def __init__(self): self.headers={};self.closed=False
        def request(self,method,url,**kw):
            calls.append((method,url,kw["json"]))
            return SimpleNamespace(status_code=200,json=lambda:receipt)
        def close(self):self.closed=True
    fake=Session()
    monkeypatch.setattr(cli_worker.requests,"Session",lambda:fake)
    args=SimpleNamespace(token_file=path,backend="http://127.0.0.1:8001",expected_job_id="fixture-job",
                         dispatch_generation=3,dispatch_reservation_id="a"*32,mock_mp4=True)
    if ok:
        client,lease=cli_worker.claim_one(args)
        assert client is fake and lease==receipt
    else:
        with pytest.raises(RuntimeError, match="did not confirm"):
            cli_worker.claim_one(args)
        assert fake.closed
    assert calls==[("POST","http://127.0.0.1:8001/v1/worker/claim",
        {"worker_id":"colab-cli-bounded","formats":["mp4-v1"],"pipelines":["mp4-passthrough-v1"],
         "job_id":"fixture-job","dispatch_generation":3,"dispatch_reservation_id":"a"*32})]

def test_cli_partial_pair_stops_before_any_provider_or_transport(monkeypatch):
    from colab import cli_worker
    def unexpected(*args,**kwargs):raise AssertionError("unexpected external call")
    monkeypatch.setattr(cli_worker,"allocation_readiness",unexpected)
    monkeypatch.setattr(cli_worker.requests,"Session",unexpected)
    args=SimpleNamespace(expected_job_id="fixture-job",dispatch_generation=1,provider=object())
    with pytest.raises(ValueError,match="Incomplete"):
        cli_worker.claim_one(args)
