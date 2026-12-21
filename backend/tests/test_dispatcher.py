"""Dispatcher controller tests. A fake worker command stands in for the GPU worker."""
from __future__ import annotations

import sys
import textwrap
import time
import uuid
from datetime import datetime, timezone

import pytest

from app.db import Database
from app.dispatcher import (Capability, Controller, Policy, capability_for, record_exit,
                            record_launch_failure, recover_expired_leases, reserve)

DEPTH = Capability(format="depth-video-v1", pipeline="vda-depth-v1",
                   command=(sys.executable, "-c", "pass", "{job_id}"))


def _db(settings) -> Database:
    db = Database(settings.db_path)
    db.initialize()
    return db


def _queue_job(settings, *, fmt="depth-video-v1", pipeline="vda-depth-v1",
               mark=False, attempts=0) -> str:
    job_id = str(uuid.uuid4())
    now = "2026-12-21T00:00:00Z"
    db = _db(settings)
    with db.transaction() as con:
        con.execute(
            """INSERT INTO jobs(id,format,pipeline,status,progress,created_at,updated_at,attempts)
               VALUES(?,?,?,'queued',0,?,?,?)""",
            (job_id, fmt, pipeline, now, now, attempts),
        )
        con.execute(
            """INSERT INTO uploads(job_id,filename,content_type,size,sha256,path,created_at)
               VALUES(?,?,?,?,?,?,?)""",
            (job_id, "in.mp4", "video/mp4", 3, "0" * 64, "/tmp/x", now),
        )
        if mark:
            con.execute("UPDATE jobs SET dispatch_requested=1 WHERE id=?", (job_id,))
    return job_id


def test_policy_rejects_unbounded_values():
    with pytest.raises(ValueError):
        Policy(max_concurrent=9)
    with pytest.raises(ValueError):
        Policy(timeout_seconds=5)


def test_smoke_queue_requires_marker(settings):
    _queue_job(settings)
    assert reserve(_db(settings), Policy(), [DEPTH], job_id=None, active=set()) is None


def test_smoke_queue_selects_marked_job_then_respects_reservation(settings):
    job_id = _queue_job(settings, mark=True)
    db = _db(settings)
    picked = reserve(db, Policy(), [DEPTH], job_id=None, active=set())
    assert picked and picked[0]["id"] == job_id
    # Immediately afterwards it is reserved and must not be selected again.
    assert reserve(db, Policy(), [DEPTH], job_id=None, active=set()) is None


def test_explicit_job_id_launches_fresh_unmarked_job(settings):
    job_id = _queue_job(settings)
    picked = reserve(_db(settings), Policy(), [DEPTH], job_id=job_id, active=set())
    assert picked and picked[0]["id"] == job_id


def test_retry_cleared_reservation_is_eligible_again(settings):
    job_id = _queue_job(settings, mark=True)
    db = _db(settings)
    policy = Policy(backoff_seconds=0, max_attempts=3)
    assert reserve(db, policy, [DEPTH], job_id=None, active=set())
    record_exit(db, job_id, code=1, policy=policy)  # clears dispatched_at, sets backoff
    assert reserve(db, policy, [DEPTH], job_id=None, active=set()), "retry must be selectable"


def test_two_controllers_cannot_reserve_same_job(settings):
    _queue_job(settings, mark=True)
    db = _db(settings)
    first = reserve(db, Policy(), [DEPTH], job_id=None, active=set())
    second = reserve(db, Policy(), [DEPTH], job_id=None, active=set())
    assert first and second is None


def test_live_lease_excludes_job(settings):
    job_id = _queue_job(settings, mark=True)
    db = _db(settings)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET status='processing' WHERE id=?", (job_id,))
        con.execute("INSERT INTO worker_leases(job_id,token_hash,worker_id,expires_at,attempt) VALUES(?,?,?,?,1)",
                    (job_id, "h", "w", time.time() + 900))
    assert reserve(db, Policy(), [DEPTH], job_id=None, active=set()) is None


def test_unsupported_pipeline_gets_visible_reason_not_launch(settings):
    job_id = _queue_job(settings, fmt="splat-video-v1", pipeline="sharp-splat-v1")
    db = _db(settings)
    assert reserve(db, Policy(), [DEPTH], job_id=job_id, active=set()) is None
    with db.read() as con:
        row = con.execute("SELECT status,error FROM jobs WHERE id=?", (job_id,)).fetchone()
    assert row["status"] == "failed" and "No worker is configured" in row["error"]


def test_capability_matching_is_exact():
    assert capability_for([DEPTH], "depth-video-v1", "vda-depth-v1") is DEPTH
    assert capability_for([DEPTH], "splat-video-v1", "sharp-splat-v1") is None


def test_exit_without_claim_retries_then_fails_visibly(settings):
    job_id = _queue_job(settings)
    db = _db(settings)
    policy = Policy(max_attempts=2, backoff_seconds=0)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET attempts=1 WHERE id=?", (job_id,))
    record_exit(db, job_id, code=1, policy=policy)
    with db.read() as con:
        row = con.execute("SELECT status,dispatched_at FROM jobs WHERE id=?", (job_id,)).fetchone()
    assert row["status"] == "queued" and row["dispatched_at"] is None
    with db.transaction() as con:
        con.execute("UPDATE jobs SET attempts=2 WHERE id=?", (job_id,))
    record_exit(db, job_id, code=1, policy=policy)
    with db.read() as con:
        row = con.execute("SELECT status,error FROM jobs WHERE id=?", (job_id,)).fetchone()
    assert row["status"] == "failed" and "Retry when a worker is available" in row["error"]


def test_claimed_job_not_touched_by_exit(settings):
    job_id = _queue_job(settings)
    db = _db(settings)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET status='processing' WHERE id=?", (job_id,))
    record_exit(db, job_id, code=1, policy=Policy())
    with db.read() as con:
        assert con.execute("SELECT status FROM jobs WHERE id=?", (job_id,)).fetchone()["status"] == "processing"


def test_expired_lease_is_recovered_without_a_claim(settings):
    job_id = _queue_job(settings, attempts=1)
    db = _db(settings)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET status='processing' WHERE id=?", (job_id,))
        con.execute("INSERT INTO worker_leases(job_id,token_hash,worker_id,expires_at,attempt) VALUES(?,?,?,?,1)",
                    (job_id, "h", "w", time.time() - 1))
    assert recover_expired_leases(db, Policy(max_attempts=2)) == 1
    with db.read() as con:
        assert con.execute("SELECT status FROM jobs WHERE id=?", (job_id,)).fetchone()["status"] == "queued"


def test_expired_lease_fails_at_attempt_limit(settings):
    job_id = _queue_job(settings, attempts=2)
    db = _db(settings)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET status='processing' WHERE id=?", (job_id,))
        con.execute("INSERT INTO worker_leases(job_id,token_hash,worker_id,expires_at,attempt) VALUES(?,?,?,?,2)",
                    (job_id, "h", "w", time.time() - 1))
    recover_expired_leases(db, Policy(max_attempts=2))
    with db.read() as con:
        row = con.execute("SELECT status,error FROM jobs WHERE id=?", (job_id,)).fetchone()
    assert row["status"] == "failed" and row["error"]


def test_initialize_drops_leases_of_non_processing_jobs(settings):
    """Leases left on finished or re-queued jobs are removed at startup."""
    job_id = _queue_job(settings)
    db = _db(settings)
    with db.transaction() as con:
        con.execute("INSERT INTO worker_leases(job_id,token_hash,worker_id,expires_at,attempt) VALUES(?,?,?,?,1)",
                    (job_id, "h", "w", time.time() + 600))
    db.initialize()
    with db.read() as con:
        assert con.execute("SELECT COUNT(*) FROM worker_leases").fetchone()[0] == 0


def test_launch_failure_is_recorded(settings):
    job_id = _queue_job(settings)
    db = _db(settings)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET attempts=1 WHERE id=?", (job_id,))
    record_launch_failure(db, job_id, Policy(max_attempts=2, backoff_seconds=120), "ENOENT")
    with db.read() as con:
        row = con.execute("SELECT status,next_attempt_at FROM jobs WHERE id=?", (job_id,)).fetchone()
    assert row["status"] == "queued" and row["next_attempt_at"] is not None


def test_spacing_persists_after_worker_exits(settings, tmp_path):
    _queue_job(settings, mark=True)
    _queue_job(settings, mark=True)
    script = tmp_path / "noop.py"
    script.write_text("pass")
    capability = Capability(format="depth-video-v1", pipeline="vda-depth-v1",
                            command=(sys.executable, str(script)))
    controller = Controller(_db(settings), Policy(launch_spacing=3600),
                            [capability], tmp_path)
    controller.tick()
    time.sleep(0.5)
    controller.poll()
    assert not controller.running
    controller.tick()
    assert not controller.running, "spacing must survive the first worker exiting"


def test_controller_launches_fake_worker_with_job_id(settings, tmp_path):
    job_id = _queue_job(settings, mark=True)
    marker = tmp_path / "launched.txt"
    script = tmp_path / "fake_worker.py"
    script.write_text(textwrap.dedent(f"""
        import sys
        open({str(marker)!r}, "w").write(sys.argv[1])
    """))
    capability = Capability(format="depth-video-v1", pipeline="vda-depth-v1",
                            command=(sys.executable, str(script), "{job_id}"))
    controller = Controller(_db(settings), Policy(launch_spacing=0), [capability], tmp_path)
    controller.tick()
    deadline = time.monotonic() + 20
    while not marker.exists() and time.monotonic() < deadline:
        time.sleep(0.1)
    controller.poll()
    assert marker.read_text() == job_id


def test_two_controllers_explicit_same_id_reserve_once(settings):
    job_id = _queue_job(settings)
    db = _db(settings)
    first = reserve(db, Policy(), [DEPTH], job_id=job_id, active=set())
    second = reserve(db, Policy(), [DEPTH], job_id=job_id, active=set())
    assert first and second is None, "an explicit id must not bypass its reservation"


def test_explicit_id_respects_retry_delay(settings):
    job_id = _queue_job(settings)
    db = _db(settings)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET next_attempt_at=? WHERE id=?", (time.time() + 600, job_id))
    assert reserve(db, Policy(), [DEPTH], job_id=job_id, active=set()) is None


def test_restart_during_unclaimed_launch_waits_out_reservation(settings):
    job_id = _queue_job(settings)
    db = _db(settings)
    assert reserve(db, Policy(reservation_seconds=1800), [DEPTH], job_id=job_id, active=set())
    # A fresh controller (empty in-memory state) after a "restart" consults the DB.
    assert reserve(_db(settings), Policy(reservation_seconds=1800), [DEPTH], job_id=job_id, active=set()) is None


def test_auto_admission_marks_only_new_jobs(settings):
    from app.dispatcher import mark_new_jobs
    old = _queue_job(settings, fmt="mp4-v1", pipeline="mp4-passthrough-v1")
    new = _queue_job(settings, fmt="mp4-v1", pipeline="mp4-passthrough-v1")
    db = _db(settings)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET created_at='2026-12-20T00:00:00Z' WHERE id=?", (old,))
        con.execute("UPDATE jobs SET created_at='2026-12-21T01:00:00Z' WHERE id=?", (new,))
    cutoff = datetime(2026, 12, 21, 0, 0, tzinfo=timezone.utc).timestamp()
    assert mark_new_jobs(db, "mp4-v1", cutoff) == 1
    with db.read() as con:
        rows = dict(con.execute("SELECT id, dispatch_requested FROM jobs").fetchall())
    assert rows[old] == 0 and rows[new] == 1


def test_timeout_terminates_worker_and_records_exit(settings, tmp_path):
    job_id = _queue_job(settings, mark=True, attempts=1)  # second attempt is the last
    script = tmp_path / "sleeper.py"
    script.write_text("import time\ntime.sleep(300)\n")
    capability = Capability(format="depth-video-v1", pipeline="vda-depth-v1",
                            command=(sys.executable, str(script)))
    controller = Controller(_db(settings), Policy(launch_spacing=0, max_attempts=2),
                            [capability], tmp_path)
    controller.tick()
    process, started, _ = controller.running[job_id]
    controller.running[job_id] = (process, started - 4000, None)  # past timeout
    controller.poll(now=time.time())
    assert not controller.running
    assert process.poll() is not None, "timed-out worker must be killed"
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        with controller.db.read() as con:
            row = con.execute("SELECT status, error FROM jobs WHERE id=?", (job_id,)).fetchone()
        if row["status"] == "failed":
            break
        time.sleep(0.1)
    assert row["status"] == "failed" and row["error"], "the final attempt must fail visibly"


def test_launch_error_keeps_job_queued_with_backoff(settings, tmp_path):
    job_id = _queue_job(settings, mark=True)
    capability = Capability(format="depth-video-v1", pipeline="vda-depth-v1",
                            command=("/nonexistent/worker-binary",))
    controller = Controller(_db(settings), Policy(launch_spacing=0, backoff_seconds=60),
                            [capability], tmp_path)
    controller.tick()
    assert not controller.running
    with controller.db.read() as con:
        row = con.execute("SELECT status, attempts, next_attempt_at FROM jobs WHERE id=?", (job_id,)).fetchone()
    assert row["status"] == "queued" and row["attempts"] == 1 and row["next_attempt_at"]
