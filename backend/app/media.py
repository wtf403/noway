"""Range-capable static file responses for sample media."""

from __future__ import annotations

import mimetypes
import os
import re
from pathlib import Path
from typing import Optional

from fastapi import HTTPException
from fastapi.responses import FileResponse, Response
from starlette.types import Receive, Scope, Send

CONTENT_TYPES = {
    ".json": "application/json",
    ".mp4": "video/mp4",
    ".m4v": "video/mp4",
    ".mov": "video/quicktime",
    ".webm": "video/webm",
    ".splat": "application/octet-stream",
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".heic": "image/heic",
}

_RANGE = re.compile(r"^bytes=(\d*)-(\d*)$")


def content_type_for(path: Path) -> str:
    return (
        CONTENT_TYPES.get(path.suffix.lower())
        or mimetypes.guess_type(path.name)[0]
        or "application/octet-stream"
    )


def resolve_file(root: Path, format: str, sample_id: str, filename: str) -> Path:
    """Map URL pieces to a file in the sample directory.

    Sample directories may be symlinks to fixture folders elsewhere on disk,
    so containment is enforced on the URL itself: each component must be a
    single path segment (no ``..``, no separators) and the final file must be
    a regular file inside the sample directory.
    """
    def segment(value: str) -> bool:
        return bool(value) and value not in (".", "..") and not value.startswith(".") \
            and "/" not in value and "\\" not in value and "\x00" not in value

    if not segment(filename):
        raise HTTPException(status_code=404, detail="Not found")
    if not segment(format) or not segment(sample_id):
        raise HTTPException(status_code=404, detail="Not found")
    base = root / format / sample_id
    if not base.is_dir():
        raise HTTPException(status_code=404, detail="Not found")
    target = base / filename
    if not target.is_file():
        raise HTTPException(status_code=404, detail="Not found")
    return target.resolve()


def file_response(path: Path, method: str, range_header: Optional[str]) -> Response:
    """Return 200 for plain GET/HEAD, or 206 with one byte range."""
    size = os.stat(path).st_size
    headers = {
        "Accept-Ranges": "bytes",
        "Cache-Control": "public, max-age=3600",
    }
    media_type = content_type_for(path)
    if not range_header:
        return FileResponse(path, media_type=media_type, headers=headers)

    match = _RANGE.match(range_header.strip())
    unsatisfiable = Response(
        status_code=416, headers={**headers, "Content-Range": f"bytes */{size}"}
    )
    if not match or size == 0:
        return unsatisfiable
    start_text, end_text = match.groups()
    if not start_text and not end_text:
        return unsatisfiable
    if start_text:
        start = int(start_text)
        end = min(int(end_text), size - 1) if end_text else size - 1
    else:
        suffix = min(int(end_text), size)
        start, end = size - suffix, size - 1
    if start >= size or start > end:
        return unsatisfiable
    return _RangeResponse(
        path=path,
        start=start,
        end=end,
        size=size,
        media_type=media_type,
        headers=headers,
        head_only=method == "HEAD",
    )


class _RangeResponse(Response):
    """Streams one byte range of a file without loading it into memory."""

    chunk_size = 1024 * 1024

    def __init__(
        self,
        *,
        path: Path,
        start: int,
        end: int,
        size: int,
        media_type: str,
        headers: dict,
        head_only: bool,
    ) -> None:
        self.path = path
        self.start = start
        self.end = end
        self.head_only = head_only
        super().__init__(
            content=None,
            status_code=206,
            media_type=media_type,
            headers={
                **headers,
                "Content-Range": f"bytes {start}-{end}/{size}",
                "Content-Length": str(end - start + 1),
            },
        )

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        await send(
            {"type": "http.response.start", "status": self.status_code, "headers": self.raw_headers}
        )
        if self.head_only:
            await send({"type": "http.response.body", "body": b"", "more_body": False})
            return
        remaining = self.end - self.start + 1
        with self.path.open("rb") as handle:
            handle.seek(self.start)
            while remaining > 0:
                chunk = handle.read(min(self.chunk_size, remaining))
                if not chunk:
                    break
                remaining -= len(chunk)
                await send(
                    {"type": "http.response.body", "body": chunk, "more_body": remaining > 0}
                )
        if remaining > 0:
            await send({"type": "http.response.body", "body": b"", "more_body": False})
