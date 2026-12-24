"""Dispatcher controller tests. A fake worker command stands in for the GPU worker."""
from __future__ import annotations

import sys
import textwrap
import time
import uuid
from types import SimpleNamespace
from datetime import datetime, timezone

import pytest

from app.db import Database
from app.dispatcher import (Capability, Controller, Policy, Reservation, capability_for, record_exit,
                            record_launch_failure, recover_expired_leases, reserve)

@pytest.fixture
def settings(tmp_path):
    """Dispatcher tests need only fabricated metadata, not ffmpeg/media fixtures."""
    return SimpleNamespace(db_path=tmp_path / "state" / "fixture.sqlite3")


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
    picked = reserve(db, policy, [DEPTH], job_id=None, active=set())
    assert picked
    assert record_exit(db, Reservation.from_job(picked[0]), code=1, policy=policy)  # clears dispatched_at, sets backoff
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
    picked = reserve(db, policy, [DEPTH], job_id=job_id, active=set())
    assert picked
    assert record_exit(db, Reservation.from_job(picked[0]), code=1, policy=policy)
    with db.read() as con:
        row = con.execute("SELECT status,dispatched_at FROM jobs WHERE id=?", (job_id,)).fetchone()
    assert row["status"] == "queued" and row["dispatched_at"] is None
    picked = reserve(db, policy, [DEPTH], job_id=job_id, active=set())
    assert picked
    assert record_exit(db, Reservation.from_job(picked[0]), code=1, policy=policy)
    with db.read() as con:
        row = con.execute("SELECT status,error FROM jobs WHERE id=?", (job_id,)).fetchone()
    assert row["status"] == "failed" and "Retry when a worker is available" in row["error"]


def test_claimed_job_not_touched_by_exit(settings):
    job_id = _queue_job(settings)
    db = _db(settings)
    picked = reserve(db, Policy(), [DEPTH], job_id=job_id, active=set())
    assert picked
    with db.transaction() as con:
        con.execute("UPDATE jobs SET status='processing' WHERE id=?", (job_id,))
    assert not record_exit(db, Reservation.from_job(picked[0]), code=1, policy=Policy())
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
    policy = Policy(max_attempts=2, backoff_seconds=120)
    picked = reserve(db, policy, [DEPTH], job_id=job_id, active=set())
    assert picked
    assert record_launch_failure(db, Reservation.from_job(picked[0]), policy, "ENOENT")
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
    process, started, _, reservation = controller.running[job_id]
    controller.running[job_id] = (process, started - 4000, None, reservation)  # past timeout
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

# Actual dispatcher/database entrypoints on fabricated metadata.
def _row(db, job_id):
    with db.read() as con:
        return dict(con.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone())


def _reserve(db, job_id, *, now=100, policy=Policy(max_attempts=3, backoff_seconds=0, reservation_seconds=60)):
    picked = reserve(db, policy, [DEPTH], job_id=job_id, active=set(), now=now)
    assert picked
    assert picked[0]["dispatched_at"] == now
    return Reservation.from_job(picked[0])


@pytest.mark.parametrize("callback", ["exit", "launch"])
def test_stale_dispatch_cannot_touch_replacement_generation(settings, callback):
    job = _queue_job(settings)
    db = _db(settings)
    first = _reserve(db, job)
    second = _reserve(_db(settings), job, now=161)
    assert second.generation == first.generation + 1
    assert first.reservation_id != second.reservation_id
    before = _row(db, job)
    policy = Policy(max_attempts=2)
    if callback == "exit":
        assert not record_exit(db, first, code=1, policy=policy)
    else:
        assert not record_launch_failure(db, first, policy, "fixture failure")
    assert _row(db, job) == before
    assert record_launch_failure(db, second, policy, "fixture failure")
    assert _row(db, job)["status"] == "failed"
    assert _row(db, job)["dispatch_reservation_id"] is None


def test_reservation_identity_cannot_be_swapped_between_jobs(settings):
    one, two = _queue_job(settings), _queue_job(settings)
    db = _db(settings)
    a, b = _reserve(db, one), _reserve(db, two)
    assert a.generation == b.generation
    before = _row(db, two)
    # Different fabricated job, same generation: identity must also match.
    forged = Reservation(two, b.generation, a.reservation_id)
    assert not record_exit(db, forged, code=1, policy=Policy())
    assert _row(db, two) == before


@pytest.mark.parametrize("state", ["archive", "malformed_archive", "cancel", "retry"])
def test_revoked_or_retried_reservation_never_changes_job(settings, state):
    job = _queue_job(settings)
    db = _db(settings)
    reservation = _reserve(db, job)
    with db.transaction() as con:
        if state in ("archive", "malformed_archive"):
            con.execute("UPDATE jobs SET deleted_at=? WHERE id=?", ("2026-12-21T00:00:00Z" if state == "archive" else "", job))
        elif state == "cancel":
            con.execute("UPDATE jobs SET status='cancelled' WHERE id=?", (job,))
        else:
            # Existing retry resets attempts and dispatched_at, not generation.
            con.execute("UPDATE jobs SET attempts=0,dispatched_at=NULL WHERE id=?", (job,))
    before = _row(db, job)
    assert not record_launch_failure(db, reservation, Policy(), "fixture failure")
    assert _row(db, job) == before


def test_duplicate_callback_is_consumed_once(settings):
    job = _queue_job(settings)
    db = _db(settings)
    reservation = _reserve(db, job)
    assert record_exit(db, reservation, code=1, policy=Policy(), now=101)
    before = _row(db, job)
    assert not record_launch_failure(db, reservation, Policy(), "duplicate", now=102)
    assert _row(db, job) == before


def test_legacy_without_reservation_never_acquires_callback_identity(settings):
    job = _queue_job(settings, attempts=1)
    db = _db(settings)
    before = _row(db, job)
    assert before["dispatch_generation"] == 0
    assert before["dispatch_reservation_id"] is None
    assert not record_exit(db, Reservation(job, 1, "a" * 32), code=1, policy=Policy())
    assert not record_exit(db, job, code=1, policy=Policy())  # obsolete caller is not authority
    assert _row(db, job) == before


def test_claim_marker_survives_lease_cleanup_and_denies_late_callback(settings, monkeypatch):
    from app import worker
    job = _queue_job(settings)
    db = _db(settings)
    reservation = _reserve(db, job)
    # Call actual metadata claim handler, no HTTP/app/credentials or actual
    # worker. Its returned lease marker cannot authenticate anything.
    monkeypatch.setattr(worker.secrets, "token_urlsafe", lambda _: "fixture-not-a-real-lease")
    fake_request = SimpleNamespace(app=SimpleNamespace(state=SimpleNamespace(
        database=db, settings=SimpleNamespace(enabled_formats=("depth-video-v1",), lease_seconds=1))))
    response = worker.claim(fake_request, worker.Claim(worker_id="fixture-worker",
        formats=["depth-video-v1"], pipelines=["vda-depth-v1"], job_id=job,
        dispatch_generation=reservation.generation, dispatch_reservation_id=reservation.reservation_id))
    assert response["job_id"] == job
    assert _row(db, job)["dispatch_claimed_generation"] == reservation.generation
    with db.transaction() as con:
        # Simulate requeue before ordinary lease cleanup; old reservation stays.
        con.execute("UPDATE jobs SET status='queued' WHERE id=?", (job,))
    db = _db(settings)
    with db.read() as con:
        assert con.execute("SELECT COUNT(*) FROM worker_leases WHERE job_id=?", (job,)).fetchone()[0] == 0
    before = _row(db, job)
    assert before["dispatch_claimed_generation"] == reservation.generation
    assert not record_launch_failure(db, reservation, Policy(max_attempts=1), "fixture failure")
    assert _row(db, job) == before


def test_controller_poll_retains_captured_reservation_identity(settings, tmp_path):
    job = _queue_job(settings)
    db = _db(settings)
    policy = Policy(max_attempts=2, reservation_seconds=60)
    first = _reserve(db, job, policy=policy)
    controller = Controller(db, policy, [DEPTH], tmp_path)
    fake_process = SimpleNamespace(poll=lambda: 1)
    controller.running[job] = (fake_process, 100, None, first)
    second = _reserve(_db(settings), job, now=161, policy=policy)
    before = _row(db, job)
    controller.poll(now=162)
    assert not controller.running
    assert _row(db, job) == before
    assert second.generation == 2


def test_model_projection_accepts_new_bookkeeping_without_client_grant(settings):
    from app.service import JobRecord, JobService
    job = _queue_job(settings)
    db = _db(settings)
    reservation = _reserve(db, job)
    record = JobRecord(**_row(db, job))
    assert record.dispatch_generation == reservation.generation
    assert record.dispatch_reservation_id == reservation.reservation_id
    assert record.dispatch_claimed_generation is None
    service = JobService(SimpleNamespace(processing_mode="external", demo_seconds=0), db, None)
    payload = service.to_job(record).model_dump()
    assert payload["status"] == "queued" and payload["scene"] is None
    assert not {"dispatch_generation", "dispatch_reservation_id", "dispatch_claimed_generation", "original_preview"} & set(payload)


@pytest.mark.parametrize("contradiction", ["lease", "result", "malformed_claim"])
def test_contradictory_metadata_denies_callback(settings, contradiction):
    job = _queue_job(settings)
    db = _db(settings)
    reservation = _reserve(db, job)
    with db.transaction() as con:
        if contradiction == "lease":
            con.execute("INSERT INTO worker_leases(job_id,token_hash,worker_id,expires_at,attempt) VALUES(?,?,?,?,1)",
                        (job, "nonusable-hash-marker", "fictional-worker", 1.0))
        elif contradiction == "result":
            con.execute("INSERT INTO worker_results(job_id,manifest_file,source_file,receipt) VALUES(?,?,?,?)",
                        (job, "fictional-manifest", "fictional-source", "{}"))
        else:
            con.execute("UPDATE jobs SET dispatch_claimed_generation='invalid' WHERE id=?", (job,))
    before = _row(db, job)
    assert not record_exit(db, reservation, code=1, policy=Policy())
    assert _row(db, job) == before


@pytest.mark.parametrize("marker", ["", "2026-12-21T00:00:00Z"])
def test_archived_queued_job_is_not_reservable_or_claimable(settings, monkeypatch, marker):
    from app import worker
    job = _queue_job(settings, mark=True)
    db = _db(settings)
    with db.transaction() as con:
        con.execute("UPDATE jobs SET deleted_at=? WHERE id=?", (marker, job))
    before = _row(db, job)
    assert reserve(db, Policy(), [DEPTH], job_id=job, active=set()) is None
    assert reserve(db, Policy(), [DEPTH], job_id=None, active=set()) is None
    monkeypatch.setattr(worker.secrets, "token_urlsafe", lambda _: "fixture-not-a-real-lease")
    request = SimpleNamespace(app=SimpleNamespace(state=SimpleNamespace(
        database=db, settings=SimpleNamespace(enabled_formats=("depth-video-v1",), lease_seconds=1))))
    response = worker.claim(request, worker.Claim(worker_id="fixture-worker",
        formats=["depth-video-v1"], pipelines=["vda-depth-v1"], job_id=job))
    assert response.status_code == 204
    assert _row(db, job) == before


def test_generation_migration_does_not_infer_old_reservation_or_claim(settings):
    job = _queue_job(settings)
    db = _db(settings)
    # Fabricate the prior schema by removing only the new additive metadata
    # from this isolated fixture, retaining an old dispatched row.
    with db.transaction() as con:
        con.execute("DROP INDEX jobs_dispatch_reservation_id")
        for column in ("dispatch_generation", "dispatch_reservation_id", "dispatch_claimed_generation"):
            con.execute(f"ALTER TABLE jobs DROP COLUMN {column}")
        con.execute("UPDATE jobs SET dispatched_at=100, attempts=1 WHERE id=?", (job,))
    migrated = _db(settings)
    row = _row(migrated, job)
    assert row["dispatched_at"] == 100 and row["attempts"] == 1
    assert row["dispatch_generation"] == 0 and row["dispatch_reservation_id"] is None
    assert row["dispatch_claimed_generation"] is None
    assert not record_launch_failure(migrated, Reservation(job, 1, "a" * 32), Policy(), "old callback")
    assert _row(migrated, job) == row
    fresh = _reserve(migrated, job, now=161)
    assert fresh.generation == 1
