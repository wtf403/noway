#!/usr/bin/env python3
"""Normalize one real clip before depth inference; never substitutes sample media."""
import argparse
from fractions import Fraction
import hashlib
import json
import math
from pathlib import Path
import shutil
import subprocess
import tempfile


def sha256(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()


def probe(path, frames=False):
    command = ['ffprobe', '-v', 'error', '-select_streams', 'v:0',
               '-show_streams', '-show_format', '-of', 'json']
    if frames:
        command += ['-show_frames', '-show_entries',
                    'frame=best_effort_timestamp_time:stream:format']
    result = subprocess.run(command + [str(path)], check=True, capture_output=True,
                            text=True, timeout=60)
    return json.loads(result.stdout)


def normalize(source, destination, seconds=None, fps=30, long_edge=1280):
    source = Path(source).resolve(strict=True)
    destination = Path(destination).absolute()
    if not source.is_file() or source.stat().st_size > 512 * 1024 * 1024:
        raise ValueError('Input must be a regular video file <=512 MiB')
    if not math.isfinite(fps) or not 1 <= fps <= 30:
        raise ValueError('Smoke FPS must be in [1,30]')
    if type(long_edge) is not int or not 32 <= long_edge <= 1280:
        raise ValueError('Smoke long edge must be in [32,1280]')
    if seconds is not None and (not math.isfinite(seconds) or not 0 < seconds <= 15):
        raise ValueError('Explicit smoke cut must be in (0,15] seconds')
    if destination.exists():
        raise FileExistsError('Refusing to overwrite normalization output')
    original = probe(source)
    stream = original['streams'][0]
    if stream.get('color_transfer') in ('smpte2084', 'arib-std-b67') or stream.get('color_primaries') == 'bt2020':
        raise ValueError('HDR/wide-gamut input requires an explicit tone-mapping recipe; SDR smoke conversion refused')
    duration = float(stream.get('duration') or original['format']['duration'])
    if not math.isfinite(duration) or duration <= 0:
        raise ValueError('Invalid source duration')
    if seconds is None and duration > 15 + 1 / fps:
        raise ValueError('Smoke input exceeds 15 seconds; explicitly select --seconds')
    if max(int(stream['width']), int(stream['height'])) > 16384:
        raise ValueError('Input geometry exceeds decoder guard')
    destination.parent.mkdir(parents=True, exist_ok=True)
    staging = Path(tempfile.mkdtemp(prefix='.normalizing-', dir=destination.parent))
    try:
        output = staging / 'source.mp4'
        # ffmpeg autorotation happens before these filters. Re-encoding bakes the
        # display transform into pixels; output metadata must have no rotation.
        ratio = f'min(1,{long_edge}/max(iw,ih))'
        filters = f"scale=w='trunc(iw*{ratio}/2)*2':h='trunc(ih*{ratio}/2)*2',setsar=1,fps={fps},setpts=PTS-STARTPTS"
        command = ['ffmpeg', '-hide_banner', '-loglevel', 'error', '-nostdin',
                   '-i', str(source), '-map', '0:v:0', '-map', '0:a:0?',
                   '-vf', filters, '-af', 'aresample=async=1:first_pts=0',
                   '-c:v', 'libx264', '-preset', 'fast', '-crf', '18',
                   '-pix_fmt', 'yuv420p', '-threads', '2', '-c:a', 'aac',
                   '-map_metadata', '-1', '-metadata:s:v:0', 'rotate=0',
                   '-movflags', '+faststart']
        if seconds is not None:
            command += ['-t', str(seconds)]
        command += [str(output)]
        subprocess.run(command, check=True, capture_output=True, timeout=180)
        actual = probe(output, frames=True)
        video = actual['streams'][0]
        width, height = int(video['width']), int(video['height'])
        if min(width, height) < 2 or max(width, height) > long_edge or width % 2 or height % 2:
            raise ValueError('Normalized geometry violates bounds')
        rotations = [float(item.get('rotation', 0)) for item in video.get('side_data_list', [])]
        rotations += [float(video.get('tags', {}).get('rotate', 0))]
        if any(abs(value) > 0.001 for value in rotations):
            raise ValueError('Normalized movie still carries display rotation')
        rate = float(Fraction(video['avg_frame_rate']))
        if abs(rate - fps) > 1e-6:
            raise ValueError('Normalized frame rate differs from requested CFR')
        timestamps = [float(frame['best_effort_timestamp_time']) for frame in actual['frames']]
        if not timestamps or any(abs(t - i / fps) > 0.001 for i, t in enumerate(timestamps)):
            raise ValueError('Normalized PTS are not a zero-origin CFR sequence')
        receipt = dict(schema_version=1, operation='ffmpeg-normalize-v1',
                       original_upload_sha256=sha256(source), source_sha256=sha256(output),
                       source='source.mp4', original_duration=duration,
                       requested_seconds=seconds, clipped=seconds is not None and seconds < duration,
                       width=width, height=height, fps=fps, frame_count=len(timestamps),
                       duration=len(timestamps) / fps, original_video=stream,
                       normalized_video=video, command=command,
                       ffmpeg_version=subprocess.check_output(['ffmpeg', '-version'], text=True).splitlines()[0],
                       limitations=['CPU media normalization; no model inference or quality certification.',
                                    'H264 yuv420p SDR output; HDR mastering metadata is not preserved.'])
        (staging / 'normalization.json').write_text(json.dumps(receipt, indent=2) + '\n')
        staging.rename(destination)
        return receipt
    finally:
        if staging.exists():
            shutil.rmtree(staging)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('input', type=Path)
    parser.add_argument('--output-dir', type=Path, required=True)
    parser.add_argument('--seconds', type=float)
    parser.add_argument('--fps', type=float, default=30)
    parser.add_argument('--long-edge', type=int, default=1280)
    args = parser.parse_args()
    result = normalize(args.input, args.output_dir, args.seconds, args.fps, args.long_edge)
    print(json.dumps({key: result[key] for key in ('source_sha256', 'width', 'height', 'frame_count', 'fps', 'clipped')}, indent=2))


if __name__ == '__main__':
    main()
