"""SQLite persistence for jobs and uploads."""

from __future__ import annotations

import sqlite3
import time
import uuid
from datetime import datetime, timezone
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
CREATE TABLE IF NOT EXISTS accounts (
    id TEXT PRIMARY KEY,
    apple_subject TEXT NOT NULL UNIQUE,
    account_scope TEXT NOT NULL UNIQUE,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    deleted_at TEXT
);
CREATE TABLE IF NOT EXISTS sessions (
    token_hash TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    last_seen_at TEXT NOT NULL,
    revoked_at TEXT
);
CREATE INDEX IF NOT EXISTS sessions_account ON sessions(account_id);
CREATE TABLE IF NOT EXISTS apple_challenges (
    nonce_hash TEXT PRIMARY KEY,
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    consumed_at TEXT
);
CREATE TABLE IF NOT EXISTS apple_grants (
    id TEXT PRIMARY KEY,
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    encrypted_refresh_token BLOB NOT NULL,
    created_at TEXT NOT NULL,
    UNIQUE(account_id, encrypted_refresh_token)
);
CREATE TABLE IF NOT EXISTS push_installations (
    account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    installation_id TEXT NOT NULL,
    token_hash TEXT,
    revision INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (account_id, installation_id)
);
CREATE TABLE IF NOT EXISTS audit_events (
    id TEXT PRIMARY KEY,
    actor_account_id TEXT,
    actor_admin TEXT,
    action TEXT NOT NULL,
    entity_type TEXT NOT NULL,
    entity_id TEXT,
    metadata TEXT NOT NULL DEFAULT '{}',
    created_at TEXT NOT NULL,
    FOREIGN KEY(actor_account_id) REFERENCES accounts(id) ON DELETE SET NULL
);
CREATE INDEX IF NOT EXISTS audit_events_created ON audit_events(created_at);
"""

class Database:
    def __init__(self, path: Path) -> None:
        self.path = path
        self._schema_ready = False

    def connect(self, *, existing_only: bool = False) -> sqlite3.Connection:
        target = self.path.resolve().as_uri() + "?mode=rw" if existing_only else str(self.path)
        connection = sqlite3.connect(
            target, timeout=30, isolation_level=None, check_same_thread=False, uri=existing_only
        )
        connection.row_factory = sqlite3.Row
        connection.execute("PRAGMA foreign_keys = ON")
        connection.execute("PRAGMA busy_timeout = 30000")
        return connection

    def initialize(self, *, maintenance_hold: bool = False) -> None:
        self._schema_ready = False
        if maintenance_hold and not self.path.is_file():
            raise sqlite3.DatabaseError("Maintenance requires existing database")
        if not maintenance_hold:
            self.path.parent.mkdir(parents=True, exist_ok=True)
        connection = self.connect(existing_only=True) if maintenance_hold else self.connect()
        try:
            # WAL must be selected outside a write transaction. A concurrent
            # first connection can briefly hold the journal-mode transition.
            if maintenance_hold:
                mode = connection.execute("PRAGMA journal_mode").fetchone()
                if mode is None or mode[0].lower() != "wal":
                    raise sqlite3.DatabaseError("Maintenance requires existing WAL database")
            else:
                self._ensure_wal(connection)
            # Serialize the schema inspection, additive DDL, index creation,
            # and startup cleanup across instances/processes on this file.
            # executescript() can implicitly COMMIT; use individual statements.
            connection.execute("BEGIN IMMEDIATE")
            has_jobs = connection.execute(
                "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'jobs'"
            ).fetchone() is not None
            if maintenance_hold:
                self._check_maintenance_preimage(connection)
                # Only schema/index changes; do not backfill queued data,
                # remove leases, seed, purge, or advance existing jobs.
                self._migrate(connection, preserve_rows=True)
            else:
                if has_jobs:
                    self._migrate(connection)
                self._create_schema(connection)
                self._migrate(connection)
                self._migrate_legacy_apple(connection)
                self._cleanup(connection)
            connection.execute("COMMIT")
            self._schema_ready = True
        except BaseException:
            self._schema_ready = False
            if connection.in_transaction:
                connection.execute("ROLLBACK")
            raise
        finally:
            connection.close()

    @staticmethod
    def _ensure_wal(connection: sqlite3.Connection) -> None:
        """Retry only a transient SQLite lock during journal negotiation."""
        deadline = time.monotonic() + 30
        while True:
            try:
                row = connection.execute("PRAGMA journal_mode = WAL").fetchone()
            except sqlite3.OperationalError as exc:
                code = getattr(exc, "sqlite_errorcode", None)
                if (code is None or (code & 0xff) not in (sqlite3.SQLITE_BUSY, sqlite3.SQLITE_LOCKED)
                        or time.monotonic() >= deadline):
                    raise
                time.sleep(0.05)
                continue
            if row is None or str(row[0]).lower() != "wal":
                raise sqlite3.DatabaseError("WAL journal mode not established")
            return

    @staticmethod
    def _create_schema(connection: sqlite3.Connection) -> None:
        """Execute the static schema without executescript's implicit COMMIT."""
        statement = ""
        for line in SCHEMA.splitlines(keepends=True):
            statement += line
            if sqlite3.complete_statement(statement):
                connection.execute(statement)
                statement = ""
        if statement.strip():
            raise sqlite3.DatabaseError("incomplete schema statement")

    @staticmethod
    def _check_maintenance_preimage(connection: sqlite3.Connection) -> None:
        tables = {r[0] for r in connection.execute(
            "SELECT name FROM sqlite_master WHERE type='table'")}
        if not {"jobs", "uploads", "worker_leases", "worker_results", "shares", "profiles"} <= tables:
            raise sqlite3.DatabaseError("Maintenance database preimage incomplete")
        columns = {r["name"] for r in connection.execute("PRAGMA table_info(jobs)")}
        baseline = {"id", "format", "pipeline", "status", "progress", "city", "owner",
                    "captured_at", "client_id", "sample_id", "scene_id", "seed_demo",
                    "error", "created_at", "updated_at", "ready_at", "finished_at",
                    "deleted_at", "restore_deadline", "dispatched_at", "next_attempt_at",
                    "attempts", "dispatch_requested"}
        additive = {"dispatch_generation", "dispatch_reservation_id", "dispatch_claimed_generation", "account_id"}
        if not baseline <= columns <= baseline | additive:
            raise sqlite3.DatabaseError("Maintenance database schema not recognized")
        if (connection.execute("SELECT 1 FROM worker_leases LIMIT 1").fetchone()
            or connection.execute("SELECT 1 FROM jobs WHERE status='processing' LIMIT 1").fetchone()):
            raise sqlite3.DatabaseError("Maintenance requires no processing jobs or leases")
        if connection.execute("SELECT 1 FROM jobs WHERE status='queued' AND pipeline='' LIMIT 1").fetchone():
            raise sqlite3.DatabaseError("Maintenance queued row requires reconciliation")

    @staticmethod
    def _migrate(connection: sqlite3.Connection, *, preserve_rows: bool = False) -> None:
        """Add columns an older database file may predate."""
        columns = {
            row["name"]
            for row in connection.execute("PRAGMA table_info(jobs)").fetchall()
        }
        if "pipeline" not in columns:
            connection.execute("ALTER TABLE jobs ADD COLUMN pipeline TEXT NOT NULL DEFAULT ''")
        if not preserve_rows:
            connection.execute("UPDATE jobs SET pipeline=CASE WHEN format='depth-video-v1' THEN 'vda-depth-v1' ELSE 'sharp-splat-v1' END WHERE pipeline=''")
        if "owner" not in columns:
            connection.execute(
                "ALTER TABLE jobs ADD COLUMN owner TEXT NOT NULL DEFAULT ''"
            )
        if "account_id" not in columns:
            connection.execute("ALTER TABLE jobs ADD COLUMN account_id TEXT REFERENCES accounts(id) ON DELETE SET NULL")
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
                           ("dispatch_requested", "INTEGER NOT NULL DEFAULT 0"),
                           ("dispatch_generation", "INTEGER NOT NULL DEFAULT 0"),
                           ("dispatch_reservation_id", "TEXT"),
                           ("dispatch_claimed_generation", "INTEGER")):
            if name not in columns:
                connection.execute(f"ALTER TABLE jobs ADD COLUMN {name} {kind}")
        # Existing names alone do not prove the dispatch schema is sound.
        # Do not silently accept a partial/incompatible prior migration.
        dispatch_columns = {
            row["name"]: (row["type"].upper(), row["notnull"], row["dflt_value"], row["pk"])
            for row in connection.execute("PRAGMA table_info(jobs)").fetchall()
        }
        for name, expected in (
            ("dispatch_generation", ("INTEGER", 1, "0", 0)),
            ("dispatch_reservation_id", ("TEXT", 0, None, 0)),
            ("dispatch_claimed_generation", ("INTEGER", 0, None, 0)),
        ):
            if dispatch_columns.get(name) != expected:
                raise sqlite3.DatabaseError(f"incompatible dispatch schema: {name}")
        # Reservation IDs are internal metadata, not credentials. Enforce
        # uniqueness among persisted reservations; generation also increases.
        connection.execute(
            "CREATE UNIQUE INDEX IF NOT EXISTS jobs_dispatch_reservation_id "
            "ON jobs(dispatch_reservation_id) WHERE dispatch_reservation_id IS NOT NULL"
        )
        index = next((
            row for row in connection.execute("PRAGMA index_list(jobs)").fetchall()
            if row["name"] == "jobs_dispatch_reservation_id"
        ), None)
        indexed_columns = [
            row["name"] for row in connection.execute(
                "PRAGMA index_info(jobs_dispatch_reservation_id)"
            ).fetchall()
        ]
        definition = connection.execute(
            "SELECT sql FROM sqlite_master WHERE type='index' AND name='jobs_dispatch_reservation_id'"
        ).fetchone()
        sql = " ".join(str(definition[0]).lower().split()) if definition is not None else ""
        if (index is None or index["unique"] != 1 or index["partial"] != 1
                or indexed_columns != ["dispatch_reservation_id"]
                or sql != ("create unique index jobs_dispatch_reservation_id "
                           "on jobs(dispatch_reservation_id) where dispatch_reservation_id is not null")):
            raise sqlite3.DatabaseError("incompatible dispatch reservation index")
        connection.execute(
            "CREATE INDEX IF NOT EXISTS jobs_owner ON jobs(owner)"
        )
        connection.execute(
            "CREATE INDEX IF NOT EXISTS jobs_trash ON jobs(deleted_at)"
        )
        connection.execute("CREATE INDEX IF NOT EXISTS jobs_account ON jobs(account_id)")

    def _migrate_legacy_apple(self, connection: sqlite3.Connection) -> None:
        """Import the separately deployed Apple service database once.

        The legacy service stored Apple subjects, opaque sessions and private
        job principals in ``apple-accounts-noway.sqlite3``.  Import is
        additive and idempotent.  Existing rows are never replaced, and the
        source remains untouched so rollback to the previous service is safe.
        """
        legacy_path = self.path.parent / "apple-accounts-noway.sqlite3"
        if not legacy_path.is_file() or legacy_path.resolve() == self.path.resolve():
            return
        try:
            legacy = sqlite3.connect(legacy_path.resolve().as_uri() + "?mode=ro", uri=True, timeout=1)
            legacy.row_factory = sqlite3.Row
            tables = {r[0] for r in legacy.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            required = {"accounts", "sessions", "private_principals", "account_cache_scopes"}
            if not required <= tables:
                legacy.close()
                return
            rows = legacy.execute(
                "SELECT a.subject, s.scope, p.principal FROM accounts a "
                "LEFT JOIN account_cache_scopes s ON s.subject=a.subject "
                "LEFT JOIN private_principals p ON p.subject=a.subject"
            ).fetchall()
            for row in rows:
                subject = str(row["subject"])
                account_id = str(uuid.uuid5(uuid.NAMESPACE_URL, "noway.apple:" + subject))
                scope = str(row["scope"] or uuid.uuid4().hex)
                now = datetime.now(timezone.utc).isoformat()
                connection.execute(
                    "INSERT OR IGNORE INTO accounts(id,apple_subject,account_scope,created_at,updated_at) VALUES(?,?,?,?,?)",
                    (account_id, subject, scope, now, now),
                )
                principal = row["principal"]
                if principal:
                    connection.execute(
                        "UPDATE jobs SET account_id=? WHERE account_id IS NULL AND (owner=? OR access_principal=?)",
                        (account_id, principal, principal),
                    )
                for session in legacy.execute("SELECT digest,expires FROM sessions WHERE subject=?", (subject,)).fetchall():
                    expires = datetime.fromtimestamp(float(session["expires"]), timezone.utc).isoformat()
                    connection.execute(
                        "INSERT OR IGNORE INTO sessions(token_hash,account_id,created_at,expires_at,last_seen_at) VALUES(?,?,?,?,?)",
                        (session["digest"], account_id, now, expires, now),
                    )
                if "grants" in tables:
                    for grant in legacy.execute("SELECT encrypted FROM grants WHERE subject=?", (subject,)).fetchall():
                        connection.execute(
                            "INSERT OR IGNORE INTO apple_grants(id,account_id,encrypted_refresh_token,created_at) VALUES(?,?,?,?)",
                            (str(uuid.uuid4()), account_id, grant["encrypted"], now),
                        )
            legacy.close()
        except (OSError, sqlite3.Error, ValueError) as exc:
            # Never start with a partially imported identity boundary. The
            # operator can repair the source and restart, while the original
            # database remains untouched for rollback.
            raise sqlite3.DatabaseError("legacy Apple account import failed") from exc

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
