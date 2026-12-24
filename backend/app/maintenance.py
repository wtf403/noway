"""Fail-closed processing maintenance admission; not a cross-process lock."""
from starlette.responses import JSONResponse

_HEADER = "x-noway-maintenance"
_ALLOWED = {"/health": b"/health", "/v1/meta": b"/v1/meta"}


class MaintenanceAdmission:
    """Mounted outermost only for a held processing app.

    Permit existing liveness/configuration routes, unchanged router/auth
    semantics. Deny everything else before handlers, body reads or mounts.
    """
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        kind = scope["type"]
        if kind == "lifespan":
            await self.app(scope, receive, send)
            return
        if kind == "websocket":
            await send({"type": "websocket.close", "code": 1013})
            return
        if kind != "http":
            return
        path = scope.get("path")
        allowed = (isinstance(path, str) and path in _ALLOWED
                   and type(scope.get("raw_path")) is bytes
                   and scope["raw_path"] == _ALLOWED[path]
                   and scope.get("method") in ("GET", "HEAD"))
        headers = {"Cache-Control": "no-store", _HEADER: "1"}
        if not allowed:
            response = JSONResponse(
                {"detail": "Processing temporarily unavailable for maintenance."},
                status_code=503,
                headers={**headers, "Retry-After": "60"},
            )
            await response(scope, receive, send)
            return

        async def tagged_send(message):
            if message["type"] == "http.response.start":
                message = dict(message)
                existing = [(k,v) for k,v in message.get("headers", [])
                            if k.lower() not in {b"cache-control", b"x-noway-maintenance"}]
                message["headers"] = existing + [(b"cache-control", b"no-store"),
                                                 (b"x-noway-maintenance", b"1")]
            await send(message)
        await self.app(scope, receive, tagged_send)
