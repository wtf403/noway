"""Regression tests for the original-MP4 branch of validate.py.

QuickTime (`qt  `) is what an iPhone writes, and upload admission accepts it,
so result validation must too. Decode, stream, hash, dimension and duration
checks stay strict.
"""
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
#: The converter package is normally importable from the checkout
#: (swift/converter). Point NOWAY_SPATIAL_CONVERTER at another copy if it is not.
if os.environ.get("NOWAY_SPATIAL_CONVERTER"):
    sys.path.insert(0, os.environ["NOWAY_SPATIAL_CONVERTER"])
sys.path.insert(0, str(HERE))

validate = pytest.importorskip("validate")


def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", *args], check=True, timeout=120)


@pytest.fixture()
def movie(tmp_path) -> Path:
    path = tmp_path / "clip.mov"
    ffmpeg("-f", "lavfi", "-i", "color=c=red:s=64x48:r=8:d=1", "-c:v", "libx264",
           "-pix_fmt", "yuv420p", str(path))
    return path


def write_bundle(directory: Path, data: bytes, brand: bytes | None = None) -> None:
    if brand is not None:
        data = data[:8] + brand + data[12:]
    (directory / "source.mp4").write_bytes(data)
    (directory / "manifest.json").write_text(json.dumps({
        "version": 1, "format": "mp4-v1", "source": "source.mp4",
        "source_bytes": len(data), "source_sha256": hashlib.sha256(data).hexdigest(),
        "mock": True, "provenance": "mock-passthrough"}))


def test_quicktime_brand_is_accepted(tmp_path, movie):
    write_bundle(tmp_path, movie.read_bytes(), brand=b"qt  ")
    report = validate.validate(tmp_path)
    assert report["sceneFormat"] == "mp4-v1"
    assert report["videoCodec"] in ("h264", "hevc")
    assert report["originalPassthrough"] is True


@pytest.mark.parametrize("brand", [b"mp42", b"isom", b"M4V "])
def test_other_admitted_brands(tmp_path, movie, brand):
    write_bundle(tmp_path, movie.read_bytes(), brand=brand)
    assert validate.validate(tmp_path)["sceneFormat"] == "mp4-v1"


def test_unknown_brand_rejected(tmp_path, movie):
    write_bundle(tmp_path, movie.read_bytes(), brand=b"zzzz")
    with pytest.raises(validate.AssetError):
        validate.validate(tmp_path)


def test_hash_mismatch_rejected(tmp_path, movie):
    data = movie.read_bytes()
    write_bundle(tmp_path, data)
    manifest = json.loads((tmp_path / "manifest.json").read_text())
    manifest["source_sha256"] = "0" * 64
    (tmp_path / "manifest.json").write_text(json.dumps(manifest))
    with pytest.raises(validate.AssetError):
        validate.validate(tmp_path)


def test_truncated_rejected(tmp_path, movie):
    data = movie.read_bytes()
    write_bundle(tmp_path, data[: len(data) // 2])
    with pytest.raises((validate.AssetError, subprocess.CalledProcessError)):
        validate.validate(tmp_path)


def test_nonvideo_rejected(tmp_path):
    junk = b"\x00\x00\x00\x14ftypqt  " + b"junk" * 64
    write_bundle(tmp_path, junk)
    with pytest.raises((validate.AssetError, subprocess.CalledProcessError)):
        validate.validate(tmp_path)


# --- display rotation ---------------------------------------------------
# An iPhone portrait clip carries a -90 display matrix. The source is returned
# byte-exact and the player applies the transform, so MP4 passthrough keeps it.
# Spatial media must still be upright.


@pytest.mark.parametrize("degrees", [90, -90, 180, 270, 45])
def test_mp4_passthrough_keeps_any_rotation(tmp_path, movie, degrees):
    rotated = tmp_path / f"rot{degrees}.mov"
    ffmpeg("-display_rotation", str(degrees), "-i", str(movie), "-c", "copy", str(rotated))
    write_bundle(tmp_path, rotated.read_bytes())
    report = validate.validate(tmp_path)
    assert report["sceneFormat"] == "mp4-v1"
    # The bytes are the original: no geometry normalization is claimed.
    assert report["sourceSHA256"] == hashlib.sha256(rotated.read_bytes()).hexdigest()
    assert "width" not in report and "height" not in report


@pytest.mark.parametrize("value", ["nan", "inf", "-inf", "not-a-number"])
def test_malformed_rotation_rejected(value):
    # NaN must not slip through a bare abs(x) % 360 comparison.
    with pytest.raises(validate.AssetError, match="Malformed"):
        validate._rotation(value, "display matrix")
    assert validate._rotation("90", "display matrix") == 90
    assert validate._rotation(-90, "display matrix") == 270
    assert validate._rotation(None, "display matrix") == 0


def test_spatial_probe_still_requires_upright(tmp_path, movie):
    """A rotated spatial media file keeps the old 0-degree-only rule."""
    rotated = tmp_path / "rot90.mov"
    ffmpeg("-display_rotation", "90", "-i", str(movie), "-c", "copy", str(rotated))
    with pytest.raises(validate.AssetError, match="rotation"):
        validate.bounded_probe(rotated)
