"""API response models (the wire format the Swift client decodes)."""

from __future__ import annotations

from typing import List, Literal, Optional

from pydantic import BaseModel, Field


class Health(BaseModel):
    status: Literal["ok"] = "ok"
    mode: Literal["mock", "external"] = "mock"


class Scene(BaseModel):
    id: str
    city: str
    caption: str
    #: Text description of the clip's first frame. Contract v2 only.
    first_frame_description: Optional[str] = None
    captured_at: str
    is_mock: bool = True
    format: Literal["splat-video-v1", "depth-video-v1"]
    manifest_url: str
    source_url: str
    cover_url: Optional[str] = None
    #: Who made the memory. Empty for the demo catalog; a client id for
    #: uploads (the same id the Swift app keeps on the device).
    owner: str = ""


class ScenesResponse(BaseModel):
    scenes: List[Scene]


class FeedResponse(BaseModel):
    scenes: List[Scene]
    #: Opaque cursor for the next page, or null at the end of the feed.
    next_cursor: Optional[str] = None


class Job(BaseModel):
    id: str
    pipeline: str = ""
    research_only: bool = False
    status: Literal["queued", "processing", "ready", "failed", "cancelled"]
    progress: float = Field(ge=0, le=1)
    scene: Optional[Scene] = None
    error: Optional[str] = None


class JobsResponse(BaseModel):
    jobs: List[Job]


class Share(BaseModel):
    #: Short public code, the last path segment of the share link.
    code: str
    url: str
    scene: Scene
    #: ISO8601 UTC creation time.
    created_at: str
    #: Optional ISO8601 UTC expiry; null means the link does not expire.
    expires_at: Optional[str] = None


class Profile(BaseModel):
    #: Unique public handle, lowercase, without the leading @.
    tag: str
    #: Display name the traveler chose.
    name: str
    created_at: str
    updated_at: str


class ProfileAvailability(BaseModel):
    #: The normalized tag that was checked.
    tag: str
    available: bool
    #: Why the tag cannot be used: invalid, reserved or taken.
    reason: Optional[Literal["invalid", "reserved", "taken"]] = None


class ProfileCreate(BaseModel):
    tag: str
    name: str
