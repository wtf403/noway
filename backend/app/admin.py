"""SQLAdmin console: a read-only CRM over the backend database.

Read-only by design. The admin opens the same SQLite file as the service
through its own SQLAlchemy engine; it never writes, so it cannot interfere
with the service's lease and idempotency transactions.

Every persisted table gets a ``ModelView`` (jobs, uploads, leases, results,
shares, profiles) and the Colab runners page is a ``BaseView`` that sits in
the same sidebar next to them.
"""

from __future__ import annotations

import secrets
import time
from pathlib import Path

from fastapi import FastAPI
from sqladmin import Admin, BaseView, ModelView, expose
from sqladmin.authentication import AuthenticationBackend
from sqladmin.models import ModelViewMeta
from sqlalchemy import MetaData, Table, create_engine
from sqlalchemy.exc import NoSuchTableError
from sqlalchemy.orm import declarative_base
from starlette.concurrency import run_in_threadpool
from starlette.requests import Request
from starlette.responses import RedirectResponse, Response

from .config import Settings
from .admin_colab_status import job_snapshot, pool_snapshot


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
        now = time.time()
        pool = await run_in_threadpool(pool_snapshot, settings.state_dir / "colab-status-v1.json", now)
        jobs = await run_in_threadpool(job_snapshot, settings.db_path, settings.admin_token, now)
        page = await self.templates.TemplateResponse(
            request,
            "colab_runners.html",
            {
                "pool": pool,
                "jobs": jobs,
                "title": "Colab runners",
            },
        )
        page.headers.update({"Cache-Control": "no-store", "Referrer-Policy": "no-referrer"})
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
