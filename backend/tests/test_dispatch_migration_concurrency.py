"""Actual SQLite cold initialization, migration and reservation invariants."""
from __future__ import annotations

import os
import sqlite3
import subprocess
import sys
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from app.db import Database
from app.dispatcher import Capability, Policy, Reservation, record_exit, record_launch_failure, reserve

DISPATCH_COLUMNS = {
    "dispatch_generation": ("INTEGER", 1, "0", 0),
    "dispatch_reservation_id": ("TEXT", 0, None, 0),
    "dispatch_claimed_generation": ("INTEGER", 0, None, 0),
}
CAPS = [Capability(format="depth-video-v1", pipeline="vda-depth-v1",
                   command=("synthetic-not-executed", "{job_id}"))]
POLICY = Policy(max_attempts=3, backoff_seconds=0, reservation_seconds=60)

def queue(db, *, pipeline="vda-depth-v1"):
    job = str(uuid.uuid4())
    now = "2026-12-21T00:00:00Z"
    with db.transaction() as con:
        con.execute(
            "INSERT INTO jobs(id,format,pipeline,status,progress,created_at,updated_at,owner) "
            "VALUES(?,?,?,'queued',0,?,?,?)",
            (job, "depth-video-v1", pipeline, now, now, "fixture-owner"),
        )
        con.execute(
            "INSERT INTO uploads(job_id,filename,content_type,size,sha256,path,created_at) "
            "VALUES(?,?,?,?,?,?,?)",
            (job, "synthetic.mp4", "video/mp4", 3, "0"*64, "/unopened/synthetic", now),
        )
    return job

def old_database(path):
    db=Database(path); db.initialize()
    job=queue(db, pipeline="")
    with db.transaction() as con:
        con.execute("DROP INDEX jobs_dispatch_reservation_id")
        for name in DISPATCH_COLUMNS:
            con.execute("ALTER TABLE jobs DROP COLUMN "+name)
    return job

def schema(path):
    with sqlite3.connect(path) as con:
        cols={r[1]:(r[2],r[3],r[4],r[5]) for r in con.execute("PRAGMA table_info(jobs)")}
        indexes={r[1]:r for r in con.execute("PRAGMA index_list(jobs)")}
        index_columns=[r[2] for r in con.execute("PRAGMA index_info(jobs_dispatch_reservation_id)")]
        sql=con.execute("SELECT sql FROM sqlite_master WHERE name='jobs_dispatch_reservation_id'").fetchone()[0]
        assert con.execute("PRAGMA journal_mode").fetchone()[0]=="wal"
        assert con.execute("PRAGMA integrity_check").fetchone()[0]=="ok"
        assert con.execute("PRAGMA foreign_key_check").fetchall()==[]
    assert {n:cols[n] for n in DISPATCH_COLUMNS}==DISPATCH_COLUMNS
    assert indexes["jobs_dispatch_reservation_id"][2]==1
    assert indexes["jobs_dispatch_reservation_id"][4]==1
    assert index_columns==["dispatch_reservation_id"]
    assert " ".join(sql.lower().split()).endswith("where dispatch_reservation_id is not null")

def row(db,job):
    with db.read() as con:return dict(con.execute("SELECT * FROM jobs WHERE id=?",(job,)).fetchone())

def initialize_parallel(path, cls=Database, count=4):
    launch=threading.Barrier(count)
    def run(_):
        launch.wait(timeout=8)
        d=cls(path); d.initialize()
        with d.read() as con:assert con.execute("SELECT 1").fetchone()[0]==1
        return True
    with ThreadPoolExecutor(count) as pool:
        assert all(pool.map(run,range(count)))

def test_legacy_cold_race_deterministic(tmp_path):
    path=tmp_path/"legacy.sqlite"
    job=old_database(path)
    barrier=threading.Barrier(2)
    class Cursor:
        def __init__(self,c):self.c=c
        def fetchall(self):
            rows=self.c.fetchall();barrier.wait(timeout=5);return rows
    class Connection:
        def __init__(self,c):self.c=c;self.first=True
        def execute(self,sql,*a):
            cur=self.c.execute(sql,*a)
            # Force the exact old stale-observation race only if inspection
            # occurs outside the SQLite write transaction. With the fix both
            # initializers reach this point under mutually exclusive locks.
            if sql.startswith("PRAGMA table_info(jobs)") and self.first:
                self.first=False
                if not self.c.in_transaction:return Cursor(cur)
            return cur
        def __getattr__(self,n):return getattr(self.c,n)
    class Instrumented(Database):
        def connect(self):return Connection(super().connect())
    initialize_parallel(path,Instrumented,count=2)
    schema(path)
    db=Database(path);db.initialize()
    r=row(db,job)
    assert (r["dispatch_generation"],r["dispatch_reservation_id"],r["dispatch_claimed_generation"])==(0,None,None)
    assert r["pipeline"]=="vda-depth-v1"

@pytest.mark.parametrize("legacy",[False,True])
def test_real_simultaneous_cold_and_already_migrated(tmp_path,legacy):
    path=tmp_path/"cold.sqlite"
    if legacy:old_database(path)
    initialize_parallel(path,count=6);schema(path)
    initialize_parallel(path,count=6);schema(path)

@pytest.mark.parametrize("legacy",[False,True])
def test_separate_processes_cold_and_migrated(tmp_path,legacy):
    path=tmp_path/"multiprocess.sqlite"
    if legacy:old_database(path)
    code=("import sys,pathlib;from app.db import Database;"
          "assert sys.stdin.read(1)=='x';"
          "Database(pathlib.Path(sys.argv[1])).initialize()")
    env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1", PYTHONPATH=str(Path(__file__).resolve().parents[1]))
    for _ in range(2):
        children=[subprocess.Popen([sys.executable,"-c",code,str(path)],stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=env) for _ in range(4)]
        try:
            for p in children:p.stdin.write(b"x");p.stdin.flush()
            for p in children:
                out,err=p.communicate(timeout=15)
                assert p.returncode==0,err.decode(errors="replace")
        finally:
            for p in children:
                if p.poll() is None:p.kill();p.wait()
        schema(path)

def test_schema_incompatible_column_rolls_back(tmp_path):
    path=tmp_path/"bad-column.sqlite";db=Database(path);db.initialize();job=queue(db,pipeline="")
    with db.transaction() as con:
        con.execute("ALTER TABLE jobs DROP COLUMN dispatch_generation")
        con.execute("ALTER TABLE jobs ADD COLUMN dispatch_generation TEXT NOT NULL DEFAULT '0'")
        con.execute("ALTER TABLE jobs DROP COLUMN dispatch_claimed_generation")
    failed=Database(path)
    with pytest.raises(sqlite3.DatabaseError,match="incompatible dispatch schema: dispatch_generation"):
        failed.initialize()
    with pytest.raises(RuntimeError):failed.connect_ready()
    with sqlite3.connect(path) as con:
        columns={r[1]:r[2] for r in con.execute("PRAGMA table_info(jobs)")}
        assert columns["dispatch_generation"]=="TEXT"
        assert "dispatch_claimed_generation" not in columns
        assert con.execute("SELECT pipeline FROM jobs WHERE id=?",(job,)).fetchone()[0]==""

def test_schema_incompatible_index_rolls_back(tmp_path):
    path=tmp_path/"bad-index.sqlite";db=Database(path);db.initialize();job=queue(db,pipeline="")
    with db.transaction() as con:
        con.execute("DROP INDEX jobs_dispatch_reservation_id")
        con.execute("CREATE INDEX jobs_dispatch_reservation_id ON jobs(dispatch_reservation_id)")
    failed=Database(path)
    with pytest.raises(sqlite3.DatabaseError,match="incompatible dispatch reservation index"):
        failed.initialize()
    with pytest.raises(RuntimeError):failed.connect_ready()
    with sqlite3.connect(path) as con:
        indexes={r[1]:r for r in con.execute("PRAGMA index_list(jobs)")}
        assert indexes["jobs_dispatch_reservation_id"][2]==0
        assert con.execute("SELECT pipeline FROM jobs WHERE id=?",(job,)).fetchone()[0]==""

def test_reservation_cas_survives_reinitialize(tmp_path):
    path=tmp_path/"cas.sqlite";job=old_database(path)
    initialize_parallel(path,count=4)
    db=Database(path);db.initialize()
    first=Reservation.from_job(reserve(db,POLICY,CAPS,job_id=job,active=set(),now=100)[0])
    assert first.generation==1
    second=Reservation.from_job(reserve(db,POLICY,CAPS,job_id=job,active=set(),now=161)[0])
    assert second.generation==2 and first.reservation_id!=second.reservation_id
    before=row(db,job);initialize_parallel(path,count=4);schema(path)
    assert row(db,job)==before
    other=queue(db)
    with pytest.raises(sqlite3.IntegrityError):
        with db.transaction() as con:
            con.execute("UPDATE jobs SET dispatch_reservation_id=? WHERE id=?",
                        (second.reservation_id,other))
    assert not record_exit(db,first,code=1,policy=POLICY,now=162)
    assert not record_launch_failure(db,first,POLICY,"synthetic",now=162)
    assert row(db,job)==before
    latch=threading.Barrier(2)
    def callback(which):
        d=Database(path);d.initialize();latch.wait(timeout=5)
        if which:return record_exit(d,second,code=1,policy=POLICY,now=163)
        return record_launch_failure(d,second,POLICY,"synthetic",now=163)
    with ThreadPoolExecutor(2) as pool:
        assert sorted(pool.map(callback,[True,False]))==[False,True]
    assert row(db,job)["dispatch_reservation_id"] is None
    schema(path)

@pytest.mark.parametrize("legacy",[False,True])
def test_cleanup_failure_rolls_back_whole_schema_transaction(tmp_path,legacy):
    path=tmp_path/"atomic.sqlite"
    job=old_database(path) if legacy else None
    class Failure(Database):
        @staticmethod
        def _cleanup(connection):
            raise sqlite3.DatabaseError("synthetic cleanup failure")
    failed=Failure(path)
    with pytest.raises(sqlite3.DatabaseError,match="synthetic cleanup failure"):
        failed.initialize()
    with pytest.raises(RuntimeError):failed.connect_ready()
    with sqlite3.connect(path) as con:
        if not legacy:
            assert con.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()==[]
        else:
            assert not set(DISPATCH_COLUMNS)&{r[1] for r in con.execute("PRAGMA table_info(jobs)")}
            assert con.execute("SELECT pipeline FROM jobs WHERE id=?",(job,)).fetchone()[0]==""
            assert not any(r[1]=="jobs_dispatch_reservation_id" for r in con.execute("PRAGMA index_list(jobs)"))
    Database(path).initialize();schema(path)

def test_real_wal_transition_with_competing_writer(tmp_path):
    path=tmp_path/"wal-lock.sqlite"
    writer=sqlite3.connect(path,isolation_level=None)
    entered=threading.Event()
    writer.execute("BEGIN IMMEDIATE")
    try:
        with ThreadPoolExecutor(1) as pool:
            def start():
                entered.set();Database(path).initialize()
            pending=pool.submit(start)
            assert entered.wait(2)
            # The first connection holds a real SQLite writer lock in rollback
            # journal mode, not a fake error response.
            threading.Event().wait(.15)
            writer.execute("COMMIT")
            pending.result(timeout=8)
    finally:
        if writer.in_transaction:writer.execute("ROLLBACK")
        writer.close()
    schema(path)

def test_wrong_partial_index_predicate_rejected(tmp_path):
    path=tmp_path/"bad-predicate.sqlite";db=Database(path);db.initialize()
    with db.transaction() as con:
        con.execute("DROP INDEX jobs_dispatch_reservation_id")
        con.execute("CREATE UNIQUE INDEX jobs_dispatch_reservation_id ON jobs(dispatch_reservation_id) "
                    "WHERE dispatch_reservation_id = 'fixture-only' -- where dispatch_reservation_id is not null")
    with pytest.raises(sqlite3.DatabaseError,match="incompatible dispatch reservation index"):
        Database(path).initialize()
