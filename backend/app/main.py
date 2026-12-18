"""FastAPI application factory and lifespan wiring."""

from __future__ import annotations

import logging
from contextlib import asynccontextmanager
from typing import AsyncIterator, Optional

import anyio
from fastapi import FastAPI, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse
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
from .demo_users import seed_demo_users
from .profiles import ProfileService
from .samples import SampleCatalog
from .service import JobService

logger = logging.getLogger("noway")
TICK_SECONDS = 0.25


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncIterator[None]:
    settings: Settings = app.state.settings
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

    app.state.settings = settings
    app.include_router(worker_router)
    app.include_router(router)
    if settings.admin_token:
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

    return app


app = create_app()
