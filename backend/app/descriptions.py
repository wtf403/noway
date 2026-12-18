"""First-frame text descriptions for clips.

Each description was written from the first frame of the clip's source video.
They are keyed by the source file's SHA-256, so a video reused under another
format or sample id gets the same text, and an upload only gets a description
when it is byte-identical to a described clip. Descriptions are static data:
the backend has no LLM credential or inference dependency at runtime.
"""

from __future__ import annotations

import hashlib
from functools import lru_cache
from pathlib import Path
from typing import Optional

#: source video SHA-256 -> description of its first frame.
DESCRIPTIONS = {
    # Cat by a fountain (depth sample 1, splat sample 1).
    "0ad8b73b7f88658c440897b862bbd65b6711ab35307234c9ba60ed7c8593fead":
        "A white cat with pale orange patches sits on the rim of a stone water "
        "basin, surrounded by ferns and a leafy tree, with a yellow fruit "
        "hanging overhead.",
    # Paris street (depth sample 2, splat sample 2).
    "35b8bda69edfe50cd8bb8094bb5efdb153fea3f6d6823fa05dd2c7900fab5819":
        "A Parisian street seen from the sidewalk: cream stone buildings with "
        "wrought-iron balconies line the road, a black street pole stands in "
        "the foreground, and the corner plaque reads \"AVENUE BOSQUET\".",
    # Grazing deer (splat sample 3).
    "74a2666e125617f5112dba091dafbe3ca2636e23a7f0857421fb64eb3cfc372e":
        "A spotted deer with branching antlers grazes in tall grass, with more "
        "deer and a row of large trees behind it in an open field.",
    # Owl on a post (splat sample 4).
    "c679d983a60b2e1660aabd1a34349cd01fbd0726a197441ef35bc676bdfb3efc":
        "A gray mottled owl perches on a wooden post in the foreground, with "
        "pale blue-gray rails and a dark, blurred background behind it.",
    # Seagull by the canal (splat sample 5).
    "1d0aca19a53dd3f8576b78c0f51a34190e381cc2595c2d21dddf358f9af28175":
        "A white and gray seagull with a yellow beak stands on a granite block "
        "atop a canal railing, with ornate buildings reflecting warm orange "
        "light in the water behind it.",
}


def _digest(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


@lru_cache(maxsize=256)
def _describe(path: str, size: int, mtime_ns: int) -> Optional[str]:
    # size/mtime are part of the key so a rewritten file is hashed again.
    try:
        return DESCRIPTIONS.get(_digest(Path(path)))
    except OSError:
        return None


def describe(path: Optional[Path]) -> Optional[str]:
    """The first-frame description of a media file, or None if it is unknown."""
    if path is None:
        return None
    try:
        stat = path.stat()
    except OSError:
        return None
    if not path.is_file():
        return None
    return _describe(str(path), stat.st_size, stat.st_mtime_ns)
