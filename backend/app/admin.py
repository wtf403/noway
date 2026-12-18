"""SQLAdmin console: a read-only CRM over the backend database.

Read-only by design. The admin opens the same SQLite file as the service
through its own SQLAlchemy engine; it never writes, so it cannot interfere
with the service's lease and idempotency transactions.

Every persisted table gets a ``ModelView`` (jobs, uploads, leases, results,
shares, profiles) and the Colab runners page is a ``BaseView`` that sits in
the same sidebar next to them.
"""

from __future__ import annotations

import html
import secrets
import sqlite3
import time
from datetime import datetime, timezone
from pathlib import Path

from fastapi import FastAPI
from sqladmin import Admin, BaseView, ModelView, expose
from sqladmin.authentication import AuthenticationBackend
from sqladmin.models import ModelViewMeta
from sqlalchemy import MetaData, Table, create_engine
from sqlalchemy.exc import NoSuchTableError
from sqlalchemy.orm import declarative_base
from starlette.requests import Request
from starlette.responses import RedirectResponse, Response

from .config import Settings


def utc_text(value: float | None) -> str:
    if value is None:
        return "never"
    return datetime.fromtimestamp(value, timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")


def lease_state(expires_at: float, now: float) -> str:
    return "expired" if expires_at <= now else "live"


def runner_rows(path: Path) -> list[dict]:
    """Current worker leases joined with their jobs; empty when the file or
    tables do not exist yet."""
    if not path.is_file():
        return []
    connection = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=5)
    connection.row_factory = sqlite3.Row
    try:
        tables = {
            row["name"]
            for row in connection.execute(
                "SELECT name FROM sqlite_master WHERE type='table'"
            )
        }
        if not {"worker_leases", "jobs"} <= tables:
            return []
        rows = connection.execute(
            """SELECT l.job_id, l.worker_id, l.expires_at, l.attempt,
                      j.status, j.format, j.pipeline, j.progress, j.owner, j.created_at
               FROM worker_leases l JOIN jobs j ON j.id = l.job_id
               ORDER BY l.worker_id, l.expires_at"""
        ).fetchall()
    finally:
        connection.close()
    now = time.time()
    return [
        {
            "job_id": row["job_id"],
            "worker_id": row["worker_id"],
            "expires_at": row["expires_at"],
            "expires": utc_text(row["expires_at"]),
            "state": lease_state(row["expires_at"], now),
            "attempt": row["attempt"],
            "status": row["status"],
            "format": row["format"],
            "pipeline": row["pipeline"],
            "progress": row["progress"],
            "owner": row["owner"],
            "created_at": row["created_at"],
        }
        for row in rows
    ]


def render_runners(rows: list[dict], selected: str, now: float) -> str:
    workers = sorted({row["worker_id"] for row in rows})
    shown = [row for row in rows if not selected or row["worker_id"] == selected]
    live = sum(1 for row in shown if row["state"] == "live")

    options = ['<option value="">All runners</option>'] + [
        f'<option value="{html.escape(worker)}"{" selected" if worker == selected else ""}>'
        f"{html.escape(worker)}</option>"
        for worker in workers
    ]
    body = []
    for row in shown:
        badge = "success" if row["state"] == "live" else "secondary"
        body.append(
            "<tr>"
            f"<td>{html.escape(row['worker_id'])}</td>"
            f"<td><code>{html.escape(row['job_id'])}</code></td>"
            f"<td>{html.escape(row['status'])}</td>"
            f"<td>{html.escape(row['pipeline'])}<br><small class=\"text-secondary\">{html.escape(row['format'])}</small></td>"
            f"<td>{row['progress']:.0%}</td>"
            f"<td>{row['attempt']}</td>"
            f"<td><span class=\"badge bg-{badge}\">{row['state']}</span><br><small>{html.escape(row['expires'])}</small></td>"
            f"<td><small>{html.escape(row['owner'] or '')}</small></td>"
            "</tr>"
        )
    if not shown:
        body.append('<tr><td colspan="8" class="text-secondary">No worker leases recorded yet.</td></tr>')

    return f"""
<div class="card">
  <div class="card-header d-flex align-items-center justify-content-between flex-wrap gap-2">
    <div>
      <h3 class="card-title mb-0">Colab runners</h3>
      <div class="text-secondary small">{len(workers)} runner(s), {live} live lease(s) &middot as of {utc_text(now)}</div>
    </div>
    <form method="get" class="d-flex gap-2">
      <select name="worker" class="form-select" onchange="this.form.submit()">
        {''.join(options)}
      </select>
      <noscript><button class="btn btn-primary">Filter</button></noscript>
    </form>
  </div>
  <div class="table-responsive">
    <table class="table card-table table-vcenter">
      <thead><tr>
        <th>Runner</th><th>Job</th><th>Job status</th><th>Pipeline</th>
        <th>Progress</th><th>Attempt</th><th>Lease</th><th>Owner</th>
      </tr></thead>
      <tbody>{''.join(body)}</tbody>
    </table>
  </div>
</div>
"""


class AdminAuth(AuthenticationBackend):
    """Single shared token: username ``admin``, password from the settings."""

    def __init__(self, token: str) -> None:
        super().__init__(secret_key=token)
        self.token = token

    async def login(self, request: Request) -> bool:
        form = await request.form()
        given = str(form.get("password", ""))
        if form.get("username") == "admin" and secrets.compare_digest(given, self.token):
            request.session.update({"admin": "admin"})
            return True
        return False

    async def logout(self, request: Request) -> Response | bool:
        request.session.clear()
        return True

    async def authenticate(self, request: Request) -> Response | bool:
        if request.session.get("admin") == "admin":
            return True
        return RedirectResponse(request.url_for("admin:login"), status_code=302)


class ColabRunnerView(BaseView):
    name = "Colab runners"
    identity = "colab-runners"
    icon = "fa-solid fa-server"
    category = "Processing"
    category_icon = "fa-solid fa-microchip"

    @expose("/colab-runners", methods=["GET"])
    async def runners(self, request: Request) -> Response:
        settings: Settings = self._admin_ref.app.state.settings  # type: ignore[attr-defined]
        selected = request.query_params.get("worker", "")
        rows = runner_rows(settings.db_path)
        page = await self.templates.TemplateResponse(
            request,
            "colab_runners.html",
            {
                "runners_html": render_runners(rows, selected, time.time()),
                "title": "Colab runners",
                "subtitle": "Worker leases recorded by the processing backend",
            },
        )
        page.headers["Cache-Control"] = "no-store"
        return page


def _table_model(engine, name: str):
    """Reflect one SQLite table into a clean SQLAlchemy model class.

    A fresh ``MetaData`` per table keeps the tables independent; the model is
    only used for listing and details, never for writes.
    """
    metadata = MetaData()
    try:
        table = Table(name, metadata, autoload_with=engine)
    except NoSuchTableError:
        return None
    base = declarative_base(metadata=metadata)
    namespace = {"__table__": table, "__module__": __name__}
    return type(name.replace("_", " ").title().replace(" ", ""), (base,), namespace)


def _model_view(model, label: str, icon: str, columns: list[str], searchable: list[str]) -> type[ModelView]:
    # The ModelView metaclass reads the model from the class keyword
    # arguments, which plain ``type(...)`` cannot pass.
    return ModelViewMeta(
        f"{label.replace(' ', '')}View",
        (ModelView,),
        {
            "name": label,
            "name_plural": label,
            "icon": icon,
            "category": "Database",
            "category_icon": "fa-solid fa-database",
            "column_list": columns,
            "column_searchable_list": searchable,
            "can_create": False,
            "can_edit": False,
            "can_delete": False,
            "can_export": True,
            "page_size": 50,
        },
        model=model,
    )


TABLE_VIEWS = (
    ("jobs", "Jobs", "fa-solid fa-film",
     ["id", "status", "format", "pipeline", "progress", "city", "owner", "created_at", "updated_at"],
     ["id", "status", "format", "pipeline", "city", "owner"]),
    ("uploads", "Uploads", "fa-solid fa-upload",
     ["job_id", "filename", "content_type", "size", "sha256", "created_at"],
     ["job_id", "filename"]),
    ("worker_leases", "Worker leases", "fa-solid fa-server",
     ["job_id", "worker_id", "expires_at", "attempt"],
     ["job_id", "worker_id"]),
    ("worker_results", "Worker results", "fa-solid fa-box-archive",
     ["job_id", "manifest_file", "source_file"],
     ["job_id", "manifest_file"]),
    ("shares", "Shares", "fa-solid fa-share-nodes",
     ["code", "job_id", "city", "caption", "created_at", "revoked_at"],
     ["code", "job_id", "city"]),
    ("profiles", "Profiles", "fa-solid fa-user",
     ["tag", "name", "created_at", "updated_at"],
     ["tag", "name"]),
)


def install_admin(app: FastAPI, settings: Settings) -> Admin:
    """Mount SQLAdmin at /admin when an admin token is configured."""
    engine = create_engine(
        f"sqlite:///{settings.db_path}",
        connect_args={"uri": True, "check_same_thread": False, "timeout": 5},
    )
    admin = Admin(
        app,
        engine=engine,
        title="Noway admin",
        templates_dir=str(Path(__file__).resolve().parent / "admin_templates"),
        authentication_backend=AdminAuth(settings.admin_token),
    )
    admin.app.state.settings = settings
    admin.add_base_view(ColabRunnerView)
    return admin


def register_table_views(admin: Admin) -> None:
    """Add one read-only ModelView per table once the schema exists.

    Called from application startup after ``Database.initialize()``: the
    tables may not exist yet when the admin is mounted.
    """
    engine = admin.engine
    for table, label, icon, columns, searchable in TABLE_VIEWS:
        model = _table_model(engine, table)
        if model is None:
            continue
        admin.add_view(_model_view(model, label, icon, columns, searchable))
