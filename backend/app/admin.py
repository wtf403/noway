"""Authentication shell for the Noway operations console.

The operations UI reads and mutates state only through ``admin_api``. SQLAdmin
is retained solely for its hardened session login and logout flow. Database
table browsers are deliberately not registered.
"""

from __future__ import annotations

import secrets
import time
from pathlib import Path

from fastapi import FastAPI
from sqladmin import Admin, BaseView, expose
from sqladmin.authentication import AuthenticationBackend
from sqlalchemy import create_engine
from starlette.concurrency import run_in_threadpool
from starlette.requests import Request
from starlette.responses import RedirectResponse, Response

from .config import Settings
from .admin_accounts import account_snapshot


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
        pool = await run_in_threadpool(account_snapshot, settings.state_dir / "colab-accounts-v1.json", now)
        page = await self.templates.TemplateResponse(
            request,
            "colab_runners.html",
            {
                "pool": pool,
                "title": "Colab runners",
            },
        )
        page.headers.update({"Cache-Control": "no-store", "Referrer-Policy": "no-referrer"})
        return page


class NowayConsoleView(BaseView):
    """The operations console backed by ``/admin/api`` rather than SQLAdmin writes."""
    name = "Operations console"
    identity = "operations-console"
    icon = "fa-solid fa-gauge-high"
    category = "Noway"
    category_icon = "fa-solid fa-film"

    @expose("/console", methods=["GET"])
    async def console(self, request: Request) -> Response:
        # The API endpoint shares the authenticated SessionMiddleware cookie.
        return RedirectResponse("/admin/api/console", status_code=307)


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
        static_files_kwargs={"directory": Path(__file__).resolve().parent / "admin_static"},
        authentication_backend=AdminAuth(settings.admin_token),
    )
    admin.app.state.settings = settings
    admin.add_base_view(ColabRunnerView)
    admin.add_base_view(NowayConsoleView)
    return admin
