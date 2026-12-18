"""Mock travelers that fill the community feed on a fresh backend.

Each traveler is an ordinary owner handle on a ready job that reuses one of
the bundled samples, so the app shows a real avatar-less author, a place and
a playable clip without any upload. Seeding is idempotent: rows are keyed by
sample and handle, and nothing is written twice.
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import List

from .config import DEPTH_FORMAT, SPLAT_FORMAT
from .service import JobService, isoformat
@dataclass(frozen=True)
class DemoTraveler:
    handle: str
    city: str
    format: str
    #: Days before now, so the feed reads newest first after seeding.
    days_ago: int


#: Verified sample places: the app names these exact clips the same way.
TRAVELERS: List[DemoTraveler] = [
    DemoTraveler("marina.p", "Lisbon", DEPTH_FORMAT, 0),
    DemoTraveler("kenji_w", "Amsterdam", SPLAT_FORMAT, 1),
    DemoTraveler("sofia.r", "Paris", DEPTH_FORMAT, 2),
    DemoTraveler("tomasz.k", "Warsaw", SPLAT_FORMAT, 3),
    DemoTraveler("avery.long", "New York", DEPTH_FORMAT, 4),
]


def seed_demo_users(service: JobService) -> int:
    """Write the demo travelers once. Returns how many rows were added."""
    if service.demo_travelers_present():
        return 0
    available = service.samples.all()
    if not available:
        return 0

    added = 0
    now = datetime.now(timezone.utc).replace(microsecond=0)
    # Round-robin over the samples so no two consecutive posts look alike.
    by_format = {
        format: [sample.sample_id for sample in available if sample.format == format]
        for format in (DEPTH_FORMAT, SPLAT_FORMAT)
    }
    used: dict[str, int] = {}
    for traveler in TRAVELERS:
        pool = by_format.get(traveler.format) or []
        if not pool:
            continue
        index = used.get(traveler.format, 0) % len(pool)
        used[traveler.format] = index + 1
        captured = now - timedelta(days=traveler.days_ago)
        if service.add_demo_scene(
            owner=traveler.handle,
            city=traveler.city,
            format=traveler.format,
            sample_id=pool[index],
            captured_at=isoformat(captured),
            ready_at=isoformat(captured),
        ):
            added += 1
    return added


__all__ = ["DemoTraveler", "TRAVELERS", "seed_demo_users"]
