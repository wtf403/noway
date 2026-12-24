"""Bounded, restart-safe launcher for external worker processes.

Run as a separate controller process (``python -m app.dispatcher``), never
inside the HTTP server: launching a worker can block for minutes and must not
stall requests. The controller never allocates a GPU itself. It starts the
configured worker command, which mints/uses its own runtime, claims one
explicit job, heartbeats, and publishes the result through the authenticated
worker API.

Guarantees:

* At most ``max_concurrent`` worker processes and one launch per
  ``launch_spacing`` seconds (spacing survives worker exit within a process).
* A job is reserved atomically (read and write in one ``BEGIN IMMEDIATE``
  transaction), so two controllers cannot both pick it. A reservation expires
  after ``reservation_seconds`` only if the worker never claimed the job.
* A job is launched only when a configured capability advertises its exact
  format and pipeline; unsupported backlog gets a visible reason, never a
  launch into a worker that cannot handle it.
* Expired worker leases are recovered independently of a new claim: the job
  returns to the queue until ``max_attempts``, then fails with a visible error.
* A worker that exits without finishing is retried with exponential backoff,
  then the job fails visibly. A ``Popen`` failure is recorded, not lost.
* Restart recovery: reservations and backoffs are persisted in the jobs table.
"""
from __future__ import annotations

import json
import logging
import os
import shlex
import signal
import string
import subprocess
import time
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional

from .db import Database
from .service import isoformat, utcnow

log = logging.getLogger("noway.dispatcher")


@dataclass(frozen=True)
class Capability:
    """One worker command and exactly what it can process."""
    format: str
    pipeline: str
    command: tuple[str, ...]

    def __post_init__(self) -> None:
        if not self.command:
            raise ValueError("A capability needs a worker command")


@dataclass(frozen=True)
class Policy:
    max_concurrent: int = 1
    launch_spacing: int = 60
    max_attempts: int = 2
    backoff_seconds: int = 120
    reservation_seconds: int = 1800
    timeout_seconds: int = 3600
    poll_seconds: int = 10

    def __post_init__(self) -> None:
        if not (1 <= self.max_concurrent <= 4 and 0 <= self.launch_spacing <= 3600
                and 1 <= self.max_attempts <= 5 and 0 <= self.backoff_seconds <= 3600
                and 60 <= self.reservation_seconds <= 7200
                and 300 <= self.timeout_seconds <= 7200 and 1 <= self.poll_seconds <= 120):
            raise ValueError("Invalid dispatcher limits")


@dataclass(frozen=True)
class Reservation:
    """Internal callback identity captured from the committed reservation.

    Not a worker credential or proof of no prior worker. Old, untracked rows
    never acquire a callback identity merely by being read.
    """
    job_id: str
    generation: int
    reservation_id: str

    @classmethod
    def from_job(cls, job: dict) -> Reservation:
        return cls(job["id"], job["dispatch_generation"], job["dispatch_reservation_id"])


def _current_unclaimed_reservation(con, reservation: Reservation):
    # A callback from an old process must not mutate a newer reservation. A
    # worker's claim marker survives deletion of its ephemeral lease.
    if (not isinstance(reservation, Reservation)
            or type(reservation.generation) is not int
            or not 1 <= reservation.generation < 2**63
            or not isinstance(reservation.reservation_id, str)
            or len(reservation.reservation_id) != 32
            or any(c not in "0123456789abcdef" for c in reservation.reservation_id)):
        return None
    return con.execute(
        """SELECT attempts FROM jobs j
           WHERE id=? AND status='queued' AND deleted_at IS NULL AND seed_demo=0
             AND dispatch_generation=? AND dispatch_reservation_id=?
             AND dispatched_at IS NOT NULL
             AND (dispatch_claimed_generation IS NULL
                  OR (typeof(dispatch_claimed_generation)='integer'
                      AND dispatch_claimed_generation >= 0
                      AND dispatch_claimed_generation < dispatch_generation))
             AND NOT EXISTS (SELECT 1 FROM worker_leases l WHERE l.job_id=j.id)
             AND NOT EXISTS (SELECT 1 FROM worker_results r WHERE r.job_id=j.id)""",
        (reservation.job_id, reservation.generation, reservation.reservation_id),
    ).fetchone()


def _columns(con) -> set[str]:
    return {row["name"] for row in con.execute("PRAGMA table_info(jobs)").fetchall()}


def capability_for(capabilities: list[Capability], fmt: str, pipeline: str) -> Optional[Capability]:
    for capability in capabilities:
        if capability.format == fmt and capability.pipeline == pipeline:
            return capability
    return None


def fail_unsupported(db: Database, job_id: str, fmt: str, pipeline: str) -> None:
    """A queued job no configured worker can process gets a visible reason."""
    stamp = isoformat(utcnow())
    with db.transaction() as con:
        con.execute(
            """UPDATE jobs SET status='failed',
               error='No worker is configured for this clip type yet. It was not processed.',
               finished_at=?, updated_at=? WHERE id=? AND status='queued'""",
            (stamp, stamp, job_id),
        )


def recover_expired_leases(db: Database, policy: Policy, now: Optional[float] = None) -> int:
    """Requeue or fail jobs whose worker lease expired, without waiting for a claim."""
    now = time.time() if now is None else now
    stamp = isoformat(utcnow())
    recovered = 0
    with db.transaction() as con:
        rows = con.execute(
            """SELECT j.id, j.attempts FROM jobs j JOIN worker_leases l ON l.job_id=j.id
               WHERE j.status='processing' AND l.expires_at <= ?""",
            (now,),
        ).fetchall()
        for row in rows:
            con.execute("DELETE FROM worker_leases WHERE job_id=?", (row["id"],))
            if row["attempts"] >= policy.max_attempts:
                con.execute(
                    """UPDATE jobs SET status='failed',
                       error='The worker stopped before publishing the clip. Retry when a worker is available.',
                       finished_at=?, updated_at=? WHERE id=? AND status='processing'""",
                    (stamp, stamp, row["id"]),
                )
            else:
                con.execute(
                    """UPDATE jobs SET status='queued', progress=0, dispatched_at=NULL,
                       next_attempt_at=? WHERE id=? AND status='processing'""",
                    (now, row["id"]),
                )
            recovered += 1
    if recovered:
        log.warning("Recovered %s job(s) with expired worker leases", recovered)
    return recovered


def mark_new_jobs(db: Database, fmt: str, since: float) -> int:
    """Opt in uploads of one format that arrived after the rollout cutoff.

    Historical backlog stays untouched: only rows created at or after
    ``since`` are marked, and a retry never clears the marker.
    """
    with db.transaction() as con:
        return con.execute(
            """UPDATE jobs SET dispatch_requested=1
               WHERE status='queued' AND format=? AND dispatch_requested=0
               AND created_at >= ?""",
            (fmt, isoformat(datetime.fromtimestamp(since, timezone.utc))),
        ).rowcount


def reserve(db: Database, policy: Policy, capabilities: list[Capability], *,
            job_id: Optional[str], active: set[str], now: Optional[float] = None):
    """Atomically reserve one eligible job. Returns (job row, capability) or None."""
    now = time.time() if now is None else now
    unsupported = None
    with db.transaction() as con:
        columns = _columns(con)
        not_batched = "AND batch_id IS NULL" if "batch_id" in columns else ""
        if job_id:
            # An explicit job id is the operator's selection: it bypasses the
            # dispatch_requested marker but not reservation, backoff or leases.
            rows = con.execute(
                f"""SELECT * FROM jobs WHERE id=? AND status='queued' AND deleted_at IS NULL AND seed_demo=0 {not_batched}
                    AND (next_attempt_at IS NULL OR next_attempt_at <= ?)
                    AND (dispatched_at IS NULL OR dispatched_at < ?)""",
                (job_id, now, now - policy.reservation_seconds),
            ).fetchall()
        else:
            rows = con.execute(
                f"""SELECT * FROM jobs WHERE status='queued' AND deleted_at IS NULL AND seed_demo=0 {not_batched}
                    -- dispatch_requested is the persistent operator marker; a
                    -- retry clears only the reservation, never eligibility
                    AND dispatch_requested=1
                    AND (next_attempt_at IS NULL OR next_attempt_at <= ?)
                    -- reserved jobs wait out the reservation; a live lease is
                    -- checked separately below
                    AND (dispatched_at IS NULL OR dispatched_at < ?)
                    ORDER BY created_at, id LIMIT 20""",
                (now, now - policy.reservation_seconds),
            ).fetchall()
        for row in rows:
            if row["id"] in active or row["attempts"] >= policy.max_attempts:
                continue
            capability = capability_for(capabilities, row["format"], row["pipeline"])
            if capability is None:
                if job_id:
                    # Recorded after this transaction commits; SQLite has no nesting.
                    unsupported = (row["id"], row["format"], row["pipeline"])
                continue
            # Read-modify-write inside BEGIN IMMEDIATE: no second controller can
            # interleave between observing and updating this row.
            leased = con.execute(
                "SELECT 1 FROM worker_leases WHERE job_id=? AND expires_at > ?",
                (row["id"], now),
            ).fetchone()
            if leased:
                continue
            generation = row["dispatch_generation"]
            if type(generation) is not int or not 0 <= generation < 2**63 - 1:
                continue
            reservation_id = uuid.uuid4().hex
            con.execute(
                """UPDATE jobs SET dispatched_at=?, attempts=attempts+1, updated_at=?,
                   dispatch_generation=?, dispatch_reservation_id=? WHERE id=?""",
                (now, isoformat(utcnow()), generation + 1, reservation_id, row["id"]),
            )
            # Return the committed generation and timestamp, not the preimage.
            reserved = dict(row)
            reserved.update(attempts=row["attempts"] + 1, dispatched_at=now,
                            dispatch_generation=generation + 1,
                            dispatch_reservation_id=reservation_id)
            if unsupported:
                fail_unsupported(db, *unsupported)
            return reserved, capability
    if unsupported:
        fail_unsupported(db, *unsupported)
    return None


def record_exit(db: Database, reservation: Reservation, *, code: int, policy: Policy,
                now: Optional[float] = None) -> bool:
    """Retry/fail only the captured, still current unclaimed reservation."""
    now = time.time() if now is None else now
    with db.transaction() as con:
        row = _current_unclaimed_reservation(con, reservation)
        if row is None:
            return False
        job_id = reservation.job_id
        if row["attempts"] >= policy.max_attempts:
            stamp = isoformat(utcnow())
            con.execute(
                """UPDATE jobs SET status='failed',
                   error='No worker completed this video after retries. Retry when a worker is available.',
                   finished_at=?, updated_at=?, dispatched_at=NULL,
                   dispatch_reservation_id=NULL, next_attempt_at=NULL
                   WHERE id=? AND status='queued'""",
                (stamp, stamp, job_id),
            )
            log.warning("Job %s failed after %s attempts (last exit %s)", job_id, row["attempts"], code)
        else:
            delay = policy.backoff_seconds * (2 ** max(0, row["attempts"] - 1))
            con.execute(
                """UPDATE jobs SET dispatched_at=NULL, dispatch_reservation_id=NULL,
                   next_attempt_at=? WHERE id=? AND status='queued'""",
                (now + delay if delay else None, job_id),
            )
            log.warning("Job %s worker exited %s; retry in %ss", job_id, code, delay)
        return True


def record_launch_failure(db: Database, reservation: Reservation, policy: Policy, error: str,
                          now: Optional[float] = None) -> bool:
    """A Popen callback can update only its own unclaimed reservation."""
    now = time.time() if now is None else now
    with db.transaction() as con:
        row = _current_unclaimed_reservation(con, reservation)
        if row is None:
            return False
        job_id = reservation.job_id
        if row["attempts"] >= policy.max_attempts:
            stamp = isoformat(utcnow())
            con.execute(
                """UPDATE jobs SET status='failed', error=?, finished_at=?, updated_at=?,
                   dispatched_at=NULL, dispatch_reservation_id=NULL, next_attempt_at=NULL
                   WHERE id=? AND status='queued'""",
                (f"Worker could not be started: {error}", stamp, stamp, job_id),
            )
        else:
            con.execute(
                """UPDATE jobs SET dispatched_at=NULL, dispatch_reservation_id=NULL,
                   next_attempt_at=? WHERE id=? AND status='queued'""",
                (now + policy.backoff_seconds if policy.backoff_seconds else None, job_id),
            )
        return True


def _terminate(process: subprocess.Popen) -> None:
    if process.poll() is not None:
        return
    try:
        os.killpg(process.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        process.wait(timeout=20)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()


class Controller:
    def __init__(self, db: Database, policy: Policy, capabilities: list[Capability],
                 workdir: Path, env: Optional[dict] = None,
                 evidence: Optional[Path] = None,
                 auto_admit: Optional[tuple[str, float]] = None) -> None:
        if not capabilities:
            raise ValueError("At least one worker capability is required")
        self.db = db
        self.policy = policy
        self.capabilities = capabilities
        self.workdir = workdir
        self.env = dict(os.environ if env is None else env)
        self.evidence = evidence
        # (format, rollout cutoff): after the smoke trial, new uploads of this
        # format are admitted automatically; older ones are never touched.
        self.auto_admit = auto_admit
        self.running: dict[str, tuple[subprocess.Popen, float, Optional[Path], Reservation]] = {}
        self.last_launch = float("-inf")

    def _launch(self, job: dict, capability: Capability) -> None:
        reservation = Reservation.from_job(job)
        command = [part.format(job_id=job["id"], format=job["format"],
                               pipeline=job["pipeline"],dispatch_generation=reservation.generation,
                               dispatch_reservation_id=reservation.reservation_id) for part in capability.command]
        log_path = None
        handle = subprocess.DEVNULL
        if self.evidence:
            self.evidence.mkdir(parents=True, exist_ok=True)
            log_path = self.evidence / f"{job['id']}-{int(time.time())}.log"
            handle = log_path.open("w")
        try:
            process = subprocess.Popen(command, cwd=self.workdir, env=self.env,
                                       stdout=handle, stderr=subprocess.STDOUT,
                                       start_new_session=True)
        except OSError as exc:
            # The reservation must not be lost: record the failed attempt.
            record_launch_failure(self.db, reservation, self.policy, type(exc).__name__)
            log.error("Launch failed for job %s (%s)", job["id"], type(exc).__name__)
            return
        finally:
            if log_path:
                handle.close()
        self.last_launch = time.time()
        self.running[job["id"]] = (process, self.last_launch, log_path, reservation)
        log.info("Launched worker pid %s for job %s (%s/%s)", process.pid, job["id"],
                 job["format"], job["pipeline"])

    def poll(self, now: Optional[float] = None) -> None:
        now = time.time() if now is None else now
        finished = []
        for job_id, (process, started, _, reservation) in self.running.items():
            code = process.poll()
            if code is None and now - started > self.policy.timeout_seconds:
                _terminate(process)
                code = process.returncode
                log.warning("Job %s worker timed out after %ss", job_id, self.policy.timeout_seconds)
            if code is not None:
                finished.append((job_id, code, reservation))
        for job_id, code, reservation in finished:
            del self.running[job_id]
            record_exit(self.db, reservation, code=code, policy=self.policy, now=now)

    def tick(self, *, job_id: Optional[str] = None, now: Optional[float] = None) -> None:
        now = time.time() if now is None else now
        self.poll(now)
        recover_expired_leases(self.db, self.policy, now)
        if self.auto_admit and not job_id:
            mark_new_jobs(self.db, *self.auto_admit)
        if len(self.running) >= self.policy.max_concurrent:
            return
        if now - self.last_launch < self.policy.launch_spacing:
            return
        picked = reserve(self.db, self.policy, self.capabilities,
                         job_id=job_id, active=set(self.running), now=now)
        if picked is not None:
            job, capability = picked
            self._launch(job, capability)

    def shutdown(self) -> None:
        for process, _, _, _ in self.running.values():
            _terminate(process)
        self.running.clear()


def capabilities_from_env(value: str) -> list[Capability]:
    """JSON list of {format, pipeline, command: [argv...]} worker capabilities."""
    entries = json.loads(value)
    if not isinstance(entries, list) or not entries:
        raise ValueError("Capabilities must be a non-empty JSON list")
    capabilities = [Capability(format=e["format"], pipeline=e["pipeline"],
                       command=tuple(e["command"])) for e in entries]
    for cap in capabilities:
        fields = {field for part in cap.command for _, field, spec, conv in string.Formatter().parse(part)
                  if field is not None and spec == "" and conv is None}
        if not {"job_id", "dispatch_generation", "dispatch_reservation_id"} <= fields:
            raise ValueError("Worker command must carry job and reservation identity")
    return capabilities


def main() -> None:
    """Run the controller until stopped. Configuration comes from the env."""
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    from .config import Settings

    settings = Settings.from_env()
    if settings.maintenance_hold:
        raise SystemExit("Dispatcher disabled during maintenance")
    # Read dispatch settings from the environment directly: config.py is shared
    # with other owners, so the dispatcher must not require fields it may not have.
    command_value = os.environ.get("NOWAY_DISPATCH_COMMAND", "")
    if not command_value:
        raise SystemExit("NOWAY_DISPATCH_COMMAND is required (worker capabilities JSON)")
    try:
        capabilities = capabilities_from_env(command_value)
    except (ValueError, KeyError, TypeError, json.JSONDecodeError) as exc:
        # Never echo the value: it may contain a path or argument with a token.
        raise SystemExit(f"NOWAY_DISPATCH_COMMAND is invalid ({type(exc).__name__})")
    job_id = os.environ.get("NOWAY_DISPATCH_JOB_ID") or None
    policy = Policy(
        max_concurrent=int(os.environ.get("NOWAY_DISPATCH_MAX_CONCURRENT", "1")),
        launch_spacing=int(os.environ.get("NOWAY_DISPATCH_SPACING", "60")),
        max_attempts=int(os.environ.get("NOWAY_DISPATCH_MAX_ATTEMPTS", "2")),
        backoff_seconds=int(os.environ.get("NOWAY_DISPATCH_BACKOFF", "120")),
        reservation_seconds=int(os.environ.get("NOWAY_DISPATCH_RESERVATION", "1800")),
        timeout_seconds=int(os.environ.get("NOWAY_DISPATCH_TIMEOUT", "3600")),
    )
    db = Database(settings.db_path)
    db.initialize()
    auto_admit = None
    rollout = os.environ.get("NOWAY_DISPATCH_ROLLOUT_AFTER", "")
    rollout_format = os.environ.get("NOWAY_DISPATCH_ROLLOUT_FORMAT", "")
    if rollout and rollout_format and os.environ.get("NOWAY_DISPATCH_SMOKE_ONLY", "1") != "1":
        auto_admit = (rollout_format, float(rollout))
    controller = Controller(db, policy, capabilities, Path.cwd(),
                            evidence=settings.state_dir / "dispatch-evidence",
                            auto_admit=auto_admit)
    log.info("Dispatcher started: %s capabilities, job=%s, policy=%s",
             len(capabilities), job_id or "smoke queue", policy)

    def stop(*_):
        controller.shutdown()
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        while True:
            try:
                controller.tick(job_id=job_id)
            except Exception as exc:  # keep the controller alive; never duplicate a launch
                log.error("Dispatch tick failed (%s); no replacement launch issued", type(exc).__name__)
            time.sleep(policy.poll_seconds)
    finally:
        controller.shutdown()


if __name__ == "__main__":
    main()
