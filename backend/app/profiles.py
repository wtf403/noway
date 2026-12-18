"""Traveler profiles: a display name plus a globally unique @tag."""

from __future__ import annotations

import re
import sqlite3
from typing import Optional

from .db import Database
from .models import Profile, ProfileAvailability
from .service import isoformat, utcnow

#: Same rules as the iOS registration screen: lowercase ASCII, digits, dot
#: and underscore, 2 to 20 characters (without the leading @).
TAG_PATTERN = re.compile(r"^[a-z0-9._]{2,20}$")
MAX_NAME_LENGTH = 40

#: Handles nobody may claim. The demo travelers are appended below so a real
#: person can never impersonate a seeded feed author.
RESERVED_TAGS = frozenset(
    {"noway", "admin", "support", "apple", "system", "root", "you", "traveler"}
)


def _reserved_tags() -> frozenset[str]:
    from .demo_users import TRAVELERS

    return RESERVED_TAGS | {traveler.handle.lower() for traveler in TRAVELERS}


class ProfileError(ValueError):
    """A profile could not be created; `status` is the HTTP error code."""

    def __init__(self, message: str, status: int = 422) -> None:
        super().__init__(message)
        self.status = status


def normalize_tag(value: Optional[str]) -> str:
    return (value or "").strip().lower().lstrip("@")


def normalize_name(value: Optional[str]) -> str:
    return " ".join((value or "").split())


class ProfileService:
    def __init__(self, database: Database) -> None:
        self.db = database

    def get(self, tag: str) -> Optional[Profile]:
        normalized = normalize_tag(tag)
        if not TAG_PATTERN.fullmatch(normalized):
            return None
        with self.db.read() as connection:
            row = connection.execute(
                "SELECT tag, name, created_at, updated_at FROM profiles WHERE tag = ?",
                (normalized,),
            ).fetchone()
        return self._profile(row) if row is not None else None

    def availability(self, tag: str) -> ProfileAvailability:
        normalized = normalize_tag(tag)
        if not TAG_PATTERN.fullmatch(normalized):
            return ProfileAvailability(tag=normalized, available=False, reason="invalid")
        if normalized in _reserved_tags():
            return ProfileAvailability(tag=normalized, available=False, reason="reserved")
        if self.get(normalized) is not None:
            return ProfileAvailability(tag=normalized, available=False, reason="taken")
        return ProfileAvailability(tag=normalized, available=True)

    def create(self, tag: str, name: str) -> Profile:
        normalized = normalize_tag(tag)
        display = normalize_name(name)
        if not TAG_PATTERN.fullmatch(normalized):
            raise ProfileError(
                "tag must be 2-20 lowercase letters, digits, dots or underscores"
            )
        if not display or len(display) > MAX_NAME_LENGTH:
            raise ProfileError(f"name must be 1-{MAX_NAME_LENGTH} characters")
        if normalized in _reserved_tags():
            raise ProfileError("that tag is reserved", status=409)

        now = isoformat(utcnow())
        try:
            with self.db.transaction() as connection:
                connection.execute(
                    "INSERT INTO profiles (tag, name, created_at, updated_at) "
                    "VALUES (?, ?, ?, ?)",
                    (normalized, display, now, now),
                )
        except sqlite3.IntegrityError as exc:
            raise ProfileError("that tag is already taken", status=409) from exc
        return Profile(tag=normalized, name=display, created_at=now, updated_at=now)

    @staticmethod
    def _profile(row: sqlite3.Row) -> Profile:
        return Profile(
            tag=row["tag"],
            name=row["name"],
            created_at=row["created_at"],
            updated_at=row["updated_at"],
        )


__all__ = [
    "MAX_NAME_LENGTH",
    "ProfileError",
    "ProfileService",
    "TAG_PATTERN",
    "normalize_name",
    "normalize_tag",
]
