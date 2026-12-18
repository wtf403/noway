"""HTML for noway.video: the landing page and one Open Graph page per share.

The markup lives in www/ so the same files can be deployed statically. This
module only fills {{PLACEHOLDER}} slots, escaping every value.
"""

from __future__ import annotations

from html import escape
from typing import Mapping

from .models import Scene, Share


def fill(template: str, values: Mapping[str, str]) -> str:
    page = template
    for name, value in values.items():
        page = page.replace("{{" + name + "}}", escape(value, quote=True))
    return page


def render_landing(template: str, base_url: str) -> str:
    return fill(
        template,
        {
            "BASE_URL": base_url,
            "OG_IMAGE": f"{base_url}/assets/icon.png",
        },
    )


def render_share_page(
    template: str, *, share: Share, scene: Scene, origin: str, icon_url: str
) -> str:
    title = (scene.caption or "Clip on Noway").strip()
    url = f"{origin}/{share.code}"
    image = f"{origin}{scene.cover_url}" if scene.cover_url else icon_url
    video = f"{origin}{scene.source_url}"
    manifest = f"{origin}{scene.manifest_url}"
    place = scene.city if scene.city and scene.city != "Sample" else "Noway"
    description = f"{title} · {place} · {scene.captured_at[:10]}"
    app_url = f"noway://share/{share.code}"
    return fill(
        template,
        {
            "TITLE": title,
            "DESCRIPTION": description,
            "URL": url,
            "CODE": share.code,
            "CITY": place,
            "CAPTURED_AT": scene.captured_at,
            "FORMAT": scene.format,
            "IMAGE_URL": image,
            "VIDEO_URL": video,
            "MANIFEST_URL": manifest,
            "APP_URL": app_url,
        },
    )
