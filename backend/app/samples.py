"""Sample media catalog and manifest validation.

The media under media/ mirrors the assets bundled with the Swift app, so the
manifests served here are byte-identical to the ones the app expects.
"""

from __future__ import annotations

import json
import logging
import os
import threading
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Dict, List, Optional, Tuple

from .descriptions import describe

logger = logging.getLogger(__name__)

SPLAT_FORMAT = "splat-video-v1"
DEPTH_FORMAT = "depth-video-v1"


@dataclass(frozen=True)
class SampleMedia:
    sample_id: str
    format: str
    directory: Path
    manifest_file: str
    title: str
    #: Relative media names referenced by the manifest (manifest not included).
    files: Tuple[str, ...]
    manifest_bytes: bytes

    @property
    def manifest_path(self) -> Path:
        return self.directory / self.manifest_file

    @property
    def source_file(self) -> Optional[str]:
        if "source.mp4" in self.files:
            return "source.mp4"
        for name in self.files:
            if name.endswith(".mp4"):
                return name
        return None

    @property
    def cover_file(self) -> Optional[str]:
        for name in self.files:
            if name.endswith((".png", ".jpg", ".jpeg")):
                return name
        return None

    @property
    def first_frame_description(self) -> Optional[str]:
        source = self.source_file
        return describe(self.directory / source) if source else None

    def caption(self) -> str:
        if self.format == DEPTH_FORMAT:
            return f"Mock depth track {self.title}"
        return f"Mock splat sequence {self.title}"


def _safe_relative(name: str) -> bool:
    candidate = Path(name)
    return (
        bool(name)
        and not candidate.is_absolute()
        and "\\" not in name
        and ".." not in candidate.parts
    )


def _referenced_files(manifest: dict) -> List[str]:
    """Collect relative media names from a manifest, preserving order."""
    wanted: List[str] = []

    def add(value: object) -> None:
        if isinstance(value, str) and _safe_relative(value) and value not in wanted:
            wanted.append(value)

    for key in ("source", "video", "depth", "foregroundAlpha", "background", "backgroundDepth"):
        add(manifest.get(key))
    frames = manifest.get("frames")
    if isinstance(frames, list):
        for frame in frames:
            if isinstance(frame, dict):
                add(frame.get("file"))
    return wanted


class SampleCatalog:
    """Loads and validates sample manifests from the media root on first use."""

    def __init__(self, media_root: Path) -> None:
        self._media_root = media_root
        self._lock = threading.Lock()
        self._samples: Optional[Dict[Tuple[str, str], SampleMedia]] = None

    def all(self) -> List[SampleMedia]:
        return list(self._loaded().values())

    def get(self, format: str, sample_id: str) -> Optional[SampleMedia]:
        return self._loaded().get((format, sample_id))

    def default_for(self, format: str) -> Optional[SampleMedia]:
        matches = [sample for sample in self.all() if sample.format == format]
        return matches[0] if matches else None

    def next_for(self, format: str, previous: Optional[SampleMedia]) -> Optional[SampleMedia]:
        """Round-robin through a format so consecutive jobs vary."""
        matches = [sample for sample in self.all() if sample.format == format]
        if not matches:
            return None
        if previous is None or previous not in matches:
            return matches[0]
        return matches[(matches.index(previous) + 1) % len(matches)]

    @staticmethod
    def captured_at(index: int, now: Optional[datetime] = None) -> datetime:
        # Deterministic per index so the demo catalog is stable across restarts.
        now = now or datetime.now(timezone.utc)
        return now.replace(microsecond=0) - timedelta(days=index, hours=index)

    def _loaded(self) -> Dict[Tuple[str, str], SampleMedia]:
        with self._lock:
            if self._samples is None:
                self._samples = self._load()
            return self._samples

    def _load(self) -> Dict[Tuple[str, str], SampleMedia]:
        samples: Dict[Tuple[str, str], SampleMedia] = {}
        if not self._media_root.is_dir():
            logger.warning("Sample media root %s does not exist", self._media_root)
            return samples
        # Sample folders may be symlinks, which Path.glob will not descend into.
        manifests = {
            SPLAT_FORMAT: "sequence.json",
            DEPTH_FORMAT: "manifest.json",
        }
        for format_dir in sorted(_subdirectories(self._media_root)):
            if format_dir.name.startswith(".") or not format_dir.is_dir():
                continue
            for sample_dir in sorted(_subdirectories(format_dir)):
                if sample_dir.name.startswith(".") or not sample_dir.is_dir():
                    continue
                for format, manifest_name in manifests.items():
                    path = sample_dir / manifest_name
                    if path.is_file():
                        self._add(samples, path, format)
        return samples

    def _add(
        self,
        samples: Dict[Tuple[str, str], SampleMedia],
        manifest_path: Path,
        expected_format: str,
    ) -> None:
        directory = manifest_path.parent
        sample_id = directory.name
        try:
            raw = manifest_path.read_bytes()
            manifest = json.loads(raw)
        except (OSError, ValueError) as exc:
            logger.warning("Skipping unreadable manifest %s: %s", manifest_path, exc)
            return
        if not isinstance(manifest, dict):
            logger.warning("Skipping non-object manifest %s", manifest_path)
            return
        if expected_format == SPLAT_FORMAT and manifest.get("format") != "splat32":
            logger.warning("Splat manifest %s has format %r", manifest_path, manifest.get("format"))
        if expected_format == DEPTH_FORMAT and manifest.get("depth") is None:
            logger.warning("Depth manifest %s has no depth track", manifest_path)
        files: List[str] = []
        for name in _referenced_files(manifest):
            if (directory / name).is_file():
                files.append(name)
            else:
                logger.warning("Manifest %s references missing file %s", manifest_path, name)
        samples[(expected_format, sample_id)] = SampleMedia(
            sample_id=sample_id,
            format=expected_format,
            directory=directory,
            manifest_file=manifest_path.name,
            title=str(manifest.get("title") or sample_id),
            files=tuple(files),
            manifest_bytes=raw,
        )


def _subdirectories(directory: Path) -> List[Path]:
    """List child entries that are directories or symlinks to directories."""
    entries: List[Path] = []
    with os.scandir(directory) as iterator:
        for entry in iterator:
            try:
                if entry.is_dir():
                    entries.append(Path(entry.path))
            except OSError:
                continue
    return entries
