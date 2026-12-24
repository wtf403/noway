"""FastAPI application factory and lifespan wiring."""

from __future__ import annotations

import logging
from contextlib import asynccontextmanager
from typing import AsyncIterator, Optional

import anyio
from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse, Response
from starlette.exceptions import HTTPException as StarletteHTTPException

from . import __version__
from .api import router
from .worker import router as worker_router
from .config import Settings
from .contract import (
    CONTRACT_HEADER,
    ContractError,
    contract_of,
    error_payload,
    is_versioned_path,
    negotiate,
    negotiation_error_payload,
)
from .db import Database
from .maintenance import MaintenanceAdmission
from .demo_users import seed_demo_users
from .profiles import ProfileService
from .samples import SampleCatalog
from .service import JobService

logger = logging.getLogger("noway")
TICK_SECONDS = 0.25
#: Methods the app uses that the read-only default CORS policy does not allow.
_APP_METHODS = ("DELETE", "POST", "OPTIONS")


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    settings: Settings = app.state.settings
    if settings.maintenance_hold:
        # Prove additive schema compatibility under a writer transaction;
        # existing hold metadata probes need neither service nor media roots.
        database = Database(settings.db_path)
        database.initialize(maintenance_hold=True)
        app.state.database = database
        yield
        return
    settings.prepare_directories()
    database = Database(settings.db_path)
    database.initialize()
    admin = getattr(app.state, "admin", None)
    if admin is not None:
        # Tables exist now, so the console can register one view per table.
        from .admin import register_table_views

        register_table_views(admin)
    service = JobService(settings, database, SampleCatalog(settings.media_root))
    app.state.database = database
    app.state.service = service
    app.state.profiles = ProfileService(database)
    try:
        service.cleanup()
    except Exception:  # pragma: no cover - cleanup must never block startup
        logger.exception("Retention cleanup failed")
    try:
        seed_demo_users(service)
    except Exception:  # pragma: no cover - the feed still works without seeds
        logger.exception("Seeding the demo travelers failed")

    async def simulate() -> None:
        while True:
            try:
                service.tick()
                # Removed clips are purged once their restore deadline passes.
                service.purge_trash()
            except Exception:  # pragma: no cover - keep the simulator alive
                logger.exception("Job simulation failed")
            await anyio.sleep(TICK_SECONDS)

    async with anyio.create_task_group() as tasks:
        tasks.start_soon(simulate)
        yield
        tasks.cancel_scope.cancel()


def create_app(settings: Optional[Settings] = None) -> FastAPI:
    settings = settings or Settings.from_env()
    app = FastAPI(
        title="Noway processing backend",
        version=__version__,
        description=(
            "Spatial processing job service. Mock mode returns bundled samples; "
            "external mode requires an authenticated worker and validated results."
        ),
        lifespan=lifespan,
    )
    app.add_middleware(CORSMiddleware, allow_origins=list(settings.cors_origins),
                       allow_methods=["GET", "HEAD"], allow_headers=["Range", CONTRACT_HEADER],
                       expose_headers=["Accept-Ranges", "Content-Range", "Content-Length", CONTRACT_HEADER])

    @app.middleware("http")
    async def contract_version(request: Request, call_next):
        """Serve each request in the contract version its client speaks.

        The app and the backend deploy independently, so the version is
        negotiated per request and echoed back; an unknown or retired version
        is rejected before any handler runs.
        """
        if not is_versioned_path(request.url.path):
            return await call_next(request)
        try:
            contract = negotiate(request.headers.get(CONTRACT_HEADER))
        except ContractError as exc:
            return JSONResponse(
                negotiation_error_payload(exc),
                status_code=exc.status,
                headers={CONTRACT_HEADER: str(1)},
            )
        request.state.contract = contract
        response = await call_next(request)
        response.headers[CONTRACT_HEADER] = str(contract.served)
        return response

    @app.middleware("http")
    async def allow_app_methods(request: Request, call_next):
        """The app removes and restores clips, but the default CORS policy is
        read-only. Only a request from an allowed origin is answered for
        DELETE/POST; everything else goes through unchanged."""
        origin = request.headers.get("origin", "")
        if request.method in _APP_METHODS and origin in settings.cors_origins:
            if request.method == "OPTIONS":
                wanted = request.headers.get("access-control-request-method", "GET")
                if wanted not in _APP_METHODS:
                    # A read preflight keeps the default read-only policy's
                    # answer; only the app's write methods are added here.
                    return await call_next(request)
                return Response(
                    status_code=204,
                    headers={
                        "Access-Control-Allow-Origin": origin,
                        "Access-Control-Allow-Methods": "GET, HEAD, POST, DELETE",
                        "Access-Control-Allow-Headers": f"Range, {CONTRACT_HEADER}, Content-Type, Accept",
                        "Access-Control-Max-Age": "600",
                    },
                )
            response = await call_next(request)
            response.headers["Access-Control-Allow-Origin"] = origin
            response.headers["Vary"] = "Origin"
            return response
        return await call_next(request)

    app.state.settings = settings
    app.include_router(worker_router)
    app.include_router(router)
    if settings.admin_token and not settings.maintenance_hold:
        from .admin import install_admin

        app.state.admin = install_admin(app, settings)

    @app.exception_handler(StarletteHTTPException)
    async def http_error(request: Request, exc: StarletteHTTPException) -> JSONResponse:
        contract = contract_of(request)
        return JSONResponse(
            error_payload(str(exc.detail), exc.status_code, contract),
            status_code=exc.status_code,
            headers=getattr(exc, "headers", None),
        )

    if settings.maintenance_hold:
        # Last added is outermost user middleware: no CORS/write handler or
        # mounted admin route can consume a request during the hold.
        app.add_middleware(MaintenanceAdmission)
    return app


app = create_app()
