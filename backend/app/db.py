"""SQLite persistence for jobs and uploads."""

from __future__ import annotations

import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path
from typing import Iterator

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
    id TEXT PRIMARY KEY,
    format TEXT NOT NULL,
    pipeline TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL,
    progress REAL NOT NULL DEFAULT 0,
    city TEXT NOT NULL DEFAULT '',
    owner TEXT NOT NULL DEFAULT '',
    captured_at TEXT,
    client_id TEXT,
    sample_id TEXT,
    scene_id TEXT,
    seed_demo INTEGER NOT NULL DEFAULT 0,
    error TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    ready_at TEXT,
    finished_at TEXT,
    -- Removed from the app: hidden everywhere, restorable until the deadline.
    deleted_at TEXT,
    restore_deadline TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS jobs_client_id
    ON jobs(client_id) WHERE client_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS jobs_status ON jobs(status);
CREATE INDEX IF NOT EXISTS jobs_finished ON jobs(finished_at);
CREATE INDEX IF NOT EXISTS jobs_owner ON jobs(owner);
CREATE INDEX IF NOT EXISTS jobs_trash ON jobs(deleted_at);

CREATE TABLE IF NOT EXISTS uploads (
    job_id TEXT PRIMARY KEY REFERENCES jobs(id) ON DELETE CASCADE,
    filename TEXT NOT NULL,
    content_type TEXT NOT NULL,
    size INTEGER NOT NULL,
    sha256 TEXT NOT NULL,
    path TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS worker_leases (
    job_id TEXT PRIMARY KEY REFERENCES jobs(id) ON DELETE CASCADE,
    token_hash TEXT NOT NULL,
    worker_id TEXT NOT NULL,
    expires_at REAL NOT NULL,
    attempt INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS worker_results (
    job_id TEXT PRIMARY KEY REFERENCES jobs(id) ON DELETE CASCADE,
    manifest_file TEXT NOT NULL,
    source_file TEXT NOT NULL,
    receipt TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS shares (
    code TEXT PRIMARY KEY,
    job_id TEXT NOT NULL REFERENCES jobs(id) ON DELETE CASCADE,
    city TEXT NOT NULL DEFAULT '',
    caption TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL,
    revoked_at TEXT
);
CREATE INDEX IF NOT EXISTS shares_job ON shares(job_id);

CREATE TABLE IF NOT EXISTS profiles (
    tag TEXT PRIMARY KEY,
    name TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
"""

class Database:
    def __init__(self, path: Path) -> None:
        self.path = path
        self._schema_ready = False

    def connect(self) -> sqlite3.Connection:
        connection = sqlite3.connect(
            str(self.path), timeout=30, isolation_level=None, check_same_thread=False
        )
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA foreign_keys = ON")
        connection.execute("PRAGMA busy_timeout = 30000")
        return connection

    def initialize(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        connection = self.connect()
        try:
            # WAL is persistent in the database file; set it once here.
            connection.execute("PRAGMA journal_mode = WAL")
            connection.execute("PRAGMA foreign_keys = ON")
            # Bring an older jobs table up to date first: the schema below
            # creates indexes on columns such a table may still be missing.
            has_jobs = connection.execute(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'jobs'"
            ).fetchone() is not None
            if has_jobs:
                self._migrate(connection)
            connection.executescript(SCHEMA)
            self._migrate(connection)
            self._cleanup(connection)
            self._schema_ready = True
        finally:
            connection.close()

    @staticmethod
    def _migrate(connection: sqlite3.Connection) -> None:
        """Add columns an older database file may predate."""
        columns = {
            row["name"]
            for row in connection.execute("PRAGMA table_info(jobs)").fetchall()
        }
        if "pipeline" not in columns:
            connection.execute("ALTER TABLE jobs ADD COLUMN pipeline TEXT NOT NULL DEFAULT ''")
        connection.execute("UPDATE jobs SET pipeline=CASE WHEN format='depth-video-v1' THEN 'vda-depth-v1' ELSE 'sharp-splat-v1' END WHERE pipeline=''")
        if "owner" not in columns:
            connection.execute(
                "ALTER TABLE jobs ADD COLUMN owner TEXT NOT NULL DEFAULT ''"
            )
        if "seed_demo" not in columns:
            connection.execute(
                "ALTER TABLE jobs ADD COLUMN seed_demo INTEGER NOT NULL DEFAULT 0"
            )
        if "deleted_at" not in columns:
            connection.execute("ALTER TABLE jobs ADD COLUMN deleted_at TEXT")
        if "restore_deadline" not in columns:
            connection.execute("ALTER TABLE jobs ADD COLUMN restore_deadline TEXT")
        for name, kind in (("dispatched_at", "REAL"), ("next_attempt_at", "REAL"),
                           ("attempts", "INTEGER NOT NULL DEFAULT 0"),
                           ("dispatch_requested", "INTEGER NOT NULL DEFAULT 0")):
            if name not in columns:
                connection.execute(f"ALTER TABLE jobs ADD COLUMN {name} {kind}")
        connection.execute(
            "CREATE INDEX IF NOT EXISTS jobs_owner ON jobs(owner)"
        )
        connection.execute(
            "CREATE INDEX IF NOT EXISTS jobs_trash ON jobs(deleted_at)"
        )

    @staticmethod
    def _cleanup(connection: sqlite3.Connection) -> None:
        """Drop rows no job can use any more, so the file does not grow forever.

        A lease is only meaningful while its job is processing: finished,
        cancelled, archived or re-queued jobs leave one behind whenever a
        worker died without publishing. Expired leases are removed too. This
        runs after migrations, when every column it reads exists.
        """
        connection.execute(
            """DELETE FROM worker_leases WHERE expires_at <= ?
               OR job_id IN (SELECT id FROM jobs WHERE status != 'processing')""",
            (time.time(),),
        )

    def connect_ready(self) -> sqlite3.Connection:
        """Connection for request handling; assumes initialize() has run."""
        if not self._schema_ready:
            raise RuntimeError("Database.initialize() must be called first")
        return self.connect()

    @contextmanager
    def transaction(self) -> Iterator[sqlite3.Connection]:
        connection = self.connect_ready()
        try:
            connection.execute("BEGIN IMMEDIATE")
            yield connection
            connection.execute("COMMIT")
        except BaseException:
            connection.execute("ROLLBACK")
            raise
        finally:
            connection.close()

    @contextmanager
    def read(self) -> Iterator[sqlite3.Connection]:
        connection = self.connect_ready()
        try:
            yield connection
        finally:
            connection.close()
