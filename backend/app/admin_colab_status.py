"""Read-only, credential-free view of runner telemetry."""
from __future__ import annotations

import hashlib
import hmac
import json
import math
import re
import sqlite3
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path

FRESH_FOR = 180
MAX_FILE = 128_000
REF = re.compile(r"[0-9a-f]{16}")
MASKED_LABEL = re.compile(r"[a-zA-Z0-9]•••@[a-zA-Z0-9]•••")
PLANS = {"free", "pro", "pro+", "ultra", "enterprise"}
GPU = {"cpu", "t4", "l4", "a100", "v100", "h100"}
STATUS = {"queued", "processing", "ready", "failed", "cancelled", "canceled", "uploading",
          "transferring", "allocating", "running", "pending"}


def utc(value: float) -> str:
    return datetime.fromtimestamp(value, timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")


def ref(secret: str, namespace: str, value: str) -> str:
    return hmac.new(secret.encode(), f"noway/colab/{namespace}\0{value}".encode(),
                    hashlib.sha256).hexdigest()[:16]


def _int(value: object) -> bool:
    return type(value) is int and 0 <= value <= 100_000


def pool_snapshot(path: Path, now: float) -> dict:
    """Never open credential files or make provider calls from an HTTP request."""
    unknown = {"state": "not connected", "as_of": None, "age": None,
               "accounts": [], "active_vms": None}
    try:
        with path.open("rb") as stream:
            raw = stream.read(MAX_FILE + 1)
        if len(raw) > MAX_FILE:
            raise ValueError
        doc = json.loads(raw)
        if not isinstance(doc, dict) or set(doc) != {"version", "observed_at", "accounts", "active_vms"}:
            raise ValueError
        marker = doc["observed_at"]
        if type(doc["version"]) is not int or doc["version"] != 1 or type(marker) not in (int, float):
            raise ValueError
        if not math.isfinite(marker) or marker > now + 10 or marker <= 0:
            raise ValueError
        if now - marker > FRESH_FOR:
            return dict(unknown, state="stale", as_of=utc(marker))
        age = max(0, int(now - marker))
        raw_accounts = doc["accounts"]
        if not isinstance(raw_accounts, list) or len(raw_accounts) > 100:
            raise ValueError
        rows, seen = [], set()
        for row in raw_accounts:
            if not isinstance(row, dict) or set(row) != {"ref", "label", "auth", "plan", "active_vms", "gpu"}:
                raise ValueError
            tag, label = row["ref"], row["label"]
            if not isinstance(tag, str) or not REF.fullmatch(tag) or tag in seen:
                raise ValueError
            seen.add(tag)
            if not isinstance(label, str) or not MASKED_LABEL.fullmatch(label):
                raise ValueError
            if row["auth"] not in ("verified", "reauthorize", "unknown"):
                raise ValueError
            if row["active_vms"] is not None and not _int(row["active_vms"]):
                raise ValueError
            rows.append({"ref": tag[:8], "label": label,
                         "auth": row["auth"], "plan": row["plan"] if isinstance(row["plan"], str) and row["plan"] in PLANS else "unknown",
                         "active_vms": row["active_vms"],
                         "gpu": row["gpu"].upper() if isinstance(row["gpu"], str) and row["gpu"] in GPU else None})
        active = doc["active_vms"]
        if active is not None and (not _int(active) or any(row["active_vms"] is None for row in rows)
                                   or sum(row["active_vms"] for row in rows) != active):
            raise ValueError
        return {"state": "available", "as_of": utc(marker), "age": age,
                "accounts": rows, "active_vms": active}
    except FileNotFoundError:
        return unknown
    except (OSError, ValueError, OverflowError, RecursionError):
        return dict(unknown, state="unavailable")


# Status groups the console colours differently. `busy` is work in flight;
# `stuck` means the server answered but nothing is advancing it.
PHASES = {"queued": "waiting", "allocating": "waiting", "running": "busy",
          "processing": "busy", "transferring": "busy", "ready": "done",
          "failed": "bad", "cancelled": "bad", "canceled": "bad"}


def job_hint(item: dict) -> str:
    """One plain sentence about what a row means for the person waiting."""
    phase, lease = item["status"], item["lease"]
    if phase == "ready":
        return "Finished; the app can download the result."
    if phase in ("failed", "cancelled", "canceled"):
        return "Stopped; the app shows an error and a retry."
    if lease == "live":
        return "A worker holds this job and is reporting on it."
    if lease == "expired":
        return "No live worker; the last worker's lease has expired."
    return "No worker is running this; it waits until one claims it."


def with_ui_fields(row: dict, now: float) -> dict:
    """Add display-only fields without touching the values tests pin."""
    phase = row["status"]
    if phase == "allocating":
        shown = "Starting"
    elif phase in ("processing", "transferring"):
        shown = "Stuck" if row["lease"] != "live" and row["percent"] is None else phase.capitalize()
    else:
        shown = phase.capitalize()
    item = dict(row, shown=shown, group=PHASES.get(phase.lower(), "other"))
    item["hint"] = job_hint(item)
    if row.get("expiry_epoch") and row["lease"] == "live":
        item["expiry_in"] = f"in {max(0, int(row['expiry_epoch'] - now)) // 60} min"
    return item


def job_snapshot(path: Path, secret: str, now: float) -> dict:
    unknown = {"state": "unavailable", "rows": [], "live": None, "jobs": None}
    if not path.is_file():
        return unknown
    try:
        with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True, timeout=1)) as db:
            db.execute("PRAGMA query_only=ON")
            db.execute("BEGIN")
            total = db.execute("SELECT count(*) FROM jobs").fetchone()[0]
            live = db.execute("SELECT count(*) FROM worker_leases WHERE expires_at > ?", (now,)).fetchone()[0]
            # Older schemas may lack worker receipt columns; missing means unknown.
            columns = {row[1] for row in db.execute("PRAGMA table_info(jobs)")}
            receipt_fields = ", ".join("j." + name if name in columns else "NULL"
                                       for name in ("worker_phase", "measured_fraction", "batch_id"))
            rows = db.execute(f"""
                SELECT j.id, j.status, {receipt_fields}, l.worker_id, l.expires_at, l.attempt
                  FROM jobs j LEFT JOIN worker_leases l ON l.job_id = j.id
                 ORDER BY COALESCE(l.expires_at > ?,0) DESC, j.updated_at DESC, j.id DESC
                 LIMIT 50
            """, (now,)).fetchall()
    except sqlite3.Error:
        return unknown
    items = []
    for job, status, worker_phase, measured, batch, worker, expiry, attempt in rows:
        lease = ("live" if expiry > now else "expired") if expiry is not None else None
        phase = status if status in STATUS else "unknown"
        if phase == "queued" and batch:
            phase = "allocating"
        elif phase == "processing" and worker_phase in {"processing", "transferring"}:
            phase = worker_phase
        # Legacy aggregate progress can reflect an estimate/demo timer. Only a
        # measured processing receipt may be rendered as inference progress.
        percent = None
        if phase == "processing" and isinstance(measured, (int, float)) and 0 <= measured <= 1:
            percent = int(measured * 100 + .5)
        items.append(with_ui_fields(
            {"job": ref(secret, "job", job), "worker": ref(secret, "worker", worker) if worker else None,
             "status": phase, "percent": percent,
             "lease": lease, "expiry": utc(expiry) if expiry is not None else None,
             "expiry_epoch": expiry, "attempt": attempt},
            now))
    return {"state": "available", "rows": items, "live": live, "jobs": total}
