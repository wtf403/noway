#!/usr/bin/env python3
"""Read-only validation of existing Noway depth-video-v1 and splat-video-v1 assets."""
import argparse
import json
import math
from pathlib import Path
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'swift/converter'))
from spatial_converter.validation import validate_asset, local_file, media_probe, finite, AssetError
from spatial_converter.checkpoints import sha256

#: MP4/QuickTime brands accepted at upload (app/service.py looks_like_video).
#: The phone writes QuickTime (`qt  `) files, so the result validator must
#: accept exactly what admission accepts; everything else stays checked below.
MP4_BRANDS = (b'isom', b'iso2', b'iso5', b'iso6', b'mp41', b'mp42', b'avc1',
              b'M4V ', b'msnv', b'dash', b'qt  ')

def _rotation(value, what):
    """A finite rotation in degrees, normalized to 0..360.

    ``float('nan')`` would silently pass a bare ``abs(x) % 360 > .001`` test,
    so a malformed value is rejected explicitly instead.
    """
    if value is None:
        return 0.0  # no rotation metadata at all: upright
    try:
        rotation = float(value)
    except (TypeError, ValueError):
        raise AssetError(f'Malformed {what} rotation') from None
    if not math.isfinite(rotation):
        raise AssetError(f'Malformed {what} rotation')
    return rotation % 360


def bounded_probe(path):
    """Cheap metadata preflight before ffprobe expands every frame timestamp."""
    result = subprocess.run(['ffprobe', '-v', 'error', '-select_streams', 'v:0',
        '-show_streams', '-show_format', '-of', 'json', str(path)],
        capture_output=True, text=True, check=True, timeout=15)
    if len(result.stdout) > 1024*1024:
        raise AssetError('Oversized ffprobe metadata')
    data = json.loads(result.stdout)
    streams = data.get('streams', [])
    if len(streams) != 1:
        raise AssetError('Expected exactly one selected video stream')
    stream = streams[0]
    for key in ('width', 'height'):
        if type(stream.get(key)) is not int or not 1 <= stream[key] <= 8192:
            raise AssetError('Media geometry exceeds validation bounds')
    if stream['width']*stream['height'] > 8192*4320:
        raise AssetError('Media pixel count exceeds validation bounds')
    for side in stream.get('side_data_list', []):
        if _rotation(side.get('rotation', 0), 'display matrix') > .001:
            raise AssetError('Bake display rotation into pixels before publication')
    if _rotation(stream.get('tags', {}).get('rotate', 0), 'tagged') > .001:
        raise AssetError('Bake tagged rotation into pixels before publication')
    duration = stream.get('duration', data.get('format', {}).get('duration'))
    if duration is not None and not 0 < finite(float(duration), 'media duration') <= 600:
        raise AssetError('Media duration exceeds validation bounds')
    count = stream.get('nb_frames')
    if count not in (None, 'N/A') and not 0 < int(count) <= 144000:
        raise AssetError('Media frame count exceeds validation bounds')
    ratio = stream.get('avg_frame_rate', '0/1').split('/')
    if len(ratio) == 2 and float(ratio[1]) != 0:
        fps = float(ratio[0])/float(ratio[1])
        if not math.isfinite(fps) or not 0 < fps <= 240:
            raise AssetError('Media fps exceeds validation bounds')
    # Metadata is untrusted; this preflight supplements process resource limits.


def validate(directory):
    root = Path(directory).resolve()
    manifest_path = root / ('manifest.json' if (root / 'manifest.json').exists() else 'sequence.json')
    raw = json.loads(manifest_path.read_text())
    if raw.get('format') == 'mp4-v1':
        source = local_file(root, 'source.mp4')
        if raw.get('source') != 'source.mp4' or raw.get('source_bytes') != source.stat().st_size or raw.get('source_sha256') != sha256(source):
            raise AssetError('Original MP4 manifest mismatch')
        with source.open('rb') as h:
            head = h.read(12)
        if len(head) < 12 or head[4:8] != b'ftyp' or head[8:12] not in MP4_BRANDS:
            raise AssetError('Original input is not a supported MP4 container')
        source_args = ['-protocol_whitelist', 'file', '-f', 'mov', '-enable_drefs', '0']
        # The phone's portrait display matrix is kept: the bytes are returned
        # exact and the player applies the transform. Rotation is therefore
        # not rejected here (unlike spatial media, which must be upright), and
        # no normalized geometry is claimed.
        probe = subprocess.run(['ffprobe', '-v', 'error', *source_args,
                                '-show_entries', 'stream=codec_type,codec_name,width,height:format=duration',
                                '-of', 'json', str(source)], capture_output=True, check=True, timeout=15)
        if len(probe.stdout) > 1024*1024:
            raise AssetError('Oversized original MP4 metadata')
        info = json.loads(probe.stdout)
        video = [s for s in info.get('streams', []) if s.get('codec_type') == 'video']
        if len(video) != 1 or video[0].get('codec_name') not in ('h264','hevc') or not all(
                type(video[0].get(k)) is int and 0 < video[0][k] <= 8192 for k in ('width','height')) \
                or video[0]['width']*video[0]['height'] > 8192*4320:
            raise AssetError('Unsupported original MP4 video')
        duration = float(info['format']['duration'])
        if not math.isfinite(duration) or not 0 < duration <= 600:
            raise AssetError('Unsupported original MP4 duration')
        # Exercise a real decode. Preserve camera orientation and the audio track unchanged.
        subprocess.run(['ffmpeg','-v','error','-xerror','-nostdin','-threads','1',*source_args,
                        '-i',str(source),'-map','0:v:0','-frames:v','1','-f','null','-'],
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, check=True, timeout=20)
        return dict(sceneFormat='mp4-v1', sourceSHA256=raw['source_sha256'], bytes=source.stat().st_size,
                    videoCodec=video[0]['codec_name'], audioCodecs=[s['codec_name'] for s in info['streams'] if s['codec_type']=='audio'],
                    originalPassthrough=True, spatialInference=False)
    refs = [raw[k] for k in ('source','video','depth','foregroundAlpha','background','backgroundDepth') if k in raw]
    refs += [f.get('file') for f in raw.get('frames', [])]
    for name in refs:
        if not isinstance(name, str) or '/' in name or '\\' in name or name in ('', '.', '..'):
            raise AssetError('Swift requires plain adjacent filenames')
    for name in set(refs):
        if Path(name).suffix.lower() in ('.mp4', '.mov', '.mkv'):
            bounded_probe(local_file(root, name))
    if (root / 'manifest.json').exists():
        report = validate_asset(root)
        report['sceneFormat'] = 'depth-video-v1'
        report['manifestSHA256'] = sha256(root / 'manifest.json')
        return report
    path = root / 'sequence.json'
    m = json.loads(path.read_text())
    if m.get('version') != 1 or m.get('format') != 'splat32':
        raise AssetError('Unsupported splat manifest')
    fps = finite(m.get('fps'), 'fps', True)
    duration = finite(m.get('duration'), 'duration', True)
    for key in ('width', 'height'):
        if type(m.get(key)) is not int or m[key] < 2:
            raise AssetError('Invalid geometry')
    finite(m.get('focalLength'), 'focalLength', True)
    if m.get('coordinateSystem') != 'opencv':
        raise AssetError('Unsupported coordinate system')
    frames = m.get('frames')
    if not isinstance(frames, list) or not frames:
        raise AssetError('No splat frames')
    reports, seen = [], set()
    for i, frame in enumerate(frames):
        t = finite(frame.get('time'), 'time')
        if (i == 0 and abs(t) > .000001) or t >= duration or (i and t <= frames[i-1]['time']):
            raise AssetError('Invalid splat timestamp order/range')
        f = local_file(root, frame.get('file'))
        if f in seen:
            raise AssetError('Duplicate splat frame path')
        seen.add(f)
        data = f.read_bytes()
        if not len(data) or len(data)%32 or len(data)>32_000_000:
            raise AssetError('Invalid splat32 payload length')
        digest = sha256(f)
        if 'bytes' in frame and frame['bytes'] != len(data):
            raise AssetError('Splat byte count mismatch')
        if 'sha256' in frame and frame['sha256'] != digest:
            raise AssetError('Splat SHA256 mismatch')
        for record in struct.iter_unpack('<6f8B', data):
            if not all(math.isfinite(x) for x in record[:6]) or any(x <= 0 for x in record[3:6]):
                raise AssetError('Invalid splat position/scale')
        reports.append(dict(file=frame['file'], sha256=digest, bytes=len(data)))
    video = local_file(root, m.get('video'))
    stream = media_probe(video)
    times = stream['timestamps']
    if float(stream['duration']) + 0.001 < duration:
        raise AssetError('Source video does not cover splat duration')
    warnings = []
    if len(times) != len(frames) or any(abs(a-b['time'])>.001 for a,b in zip(times,frames)):
        warnings.append('Source video clock differs from splat clock: benchmark alignment review required')
    if abs(float(stream['duration'])-duration)>max(1/fps,.01)+1e-6:
        warnings.append('Source video duration differs: benchmark alignment review required')
    return dict(sceneFormat='splat-video-v1', manifestSHA256=sha256(path),
                frames=len(frames), sourceSHA256=sha256(video), artifacts=reports, warnings=warnings,
                limitations=['Structural CPU validation only; no GPU inference or perceptual quality certification.'])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('directory', type=Path)
    p.add_argument('--report', type=Path)
    a = p.parse_args()
    try:
        report = dict(ok=True, **validate(a.directory))
    except (ValueError, OSError, KeyError, TypeError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as e:
        report = dict(ok=False, error=str(e))
    encoded = json.dumps(report, indent=2, allow_nan=False)+'\n'
    if a.report:
        a.report.write_text(encoded)
    print(encoded)
    return 0 if report['ok'] else 1

if __name__ == '__main__':
    raise SystemExit(main())
