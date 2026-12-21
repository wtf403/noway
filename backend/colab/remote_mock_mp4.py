"""Mock MP4 guest. CONFIG is injected by cli_worker; transcode only, no inference."""
import base64
import hashlib
import json
from pathlib import Path
import subprocess
import zipfile


def run(command, **kwargs):
    completed = subprocess.run(command, capture_output=True, text=True, timeout=600, **kwargs)
    if completed.returncode:
        raise RuntimeError(f'Command failed ({completed.returncode}): {command[0]}')
    return completed.stdout


def gpu_identity():
    """Actual accelerator of this session, or an explicit CPU record. Never inferred."""
    try:
        name = run(['nvidia-smi', '--query-gpu=name', '--format=csv,noheader']).strip().splitlines()[0]
    except (OSError, RuntimeError, IndexError):
        name = None
    cuda = False
    try:
        import torch
        cuda = bool(torch.cuda.is_available())
        if cuda and not name:
            name = torch.cuda.get_device_name(0)
    except ImportError:
        pass
    return dict(accelerator=name or 'cpu', cuda_available=cuda)


def execute(config):
    # The runtime uses /content; tests may point this at a temporary directory.
    root = Path(config.get('root') or '/content/noway-cli')
    root.mkdir(exist_ok=True)
    job = root / config['job_id']
    # A retried job must not fail forever on an existing directory, but it must
    # never reuse or overwrite earlier output either: each attempt gets its own.
    attempt = 1
    while True:
        work = job / f'attempt-{attempt}'
        try:
            work.mkdir(parents=True)
        except FileExistsError:
            attempt += 1
            continue
        break
    upload = Path(config['upload_path']) if config.get('upload_path') else job / 'upload.mp4'
    if not config.get('upload_path'):
        upload.write_bytes(base64.b64decode(config['input']))
    if hashlib.sha256(upload.read_bytes()).hexdigest() != config['upload_sha256']:
        raise ValueError('Upload hash mismatch')
    gpu = gpu_identity()
    # Admission: the requested accelerator must be the actual one. A CPU
    # session must never pass for a T4 trial, and a differently named GPU
    # (e.g. L4 when T4 was requested) is rejected too.
    expected = config.get('expected_gpu')
    if expected:
        actual = gpu['accelerator'].upper().replace('TESLA ', '')
        wanted = expected.upper()
        if not gpu['accelerator'] or gpu['accelerator'] == 'cpu' or f' {wanted}' not in f' {actual}':
            raise RuntimeError(f'Requested {expected}; actual accelerator {gpu["accelerator"]!r}')
    probe_source = json.loads(run(['ffprobe', '-v', 'error', '-show_streams', '-show_format',
                                   '-of', 'json', str(upload)]))
    if config.get('passthrough'):
        # Server contract: the returned MP4 must match the original upload's
        # hash exactly. This mode copies the clip unchanged and says so; it is
        # still an explicit mock result, not inference.
        source = work / 'source.mp4'
        source.write_bytes(upload.read_bytes())
        probe = probe_source
        operation = 'exact-copy-passthrough'
    else:
        # This trial is explicitly a mock: a real transcode of the user's clip,
        # not depth inference. The accelerator identity is recorded as observed.
        source = work / 'source.mp4'
        command = ['ffmpeg', '-nostdin', '-y', '-v', 'error', '-i', str(upload),
                   '-map', '0:v:0', '-map', '0:a?', '-c:v', 'libx264', '-preset', 'veryfast',
                   '-pix_fmt', 'yuv420p', '-vf', 'scale=trunc(iw/2)*2:trunc(ih/2)*2',
                   '-c:a', 'aac', '-ac', '2', '-movflags', '+faststart']
        if config.get('seconds'):
            command += ['-t', str(config['seconds'])]
        run(command + [str(source)])
        probe = json.loads(run(['ffprobe', '-v', 'error', '-show_streams', '-show_format',
                                '-of', 'json', str(source)]))
        operation = 'ffmpeg-cpu-transcode'
    video = next(stream for stream in probe['streams'] if stream['codec_type'] == 'video')
    audio = next((stream for stream in probe['streams'] if stream['codec_type'] == 'audio'), None)
    if video['width'] % 2 or video['height'] % 2:
        raise ValueError('Odd video dimensions are not iPhone compatible')
    if audio is not None and audio['codec_name'] != 'aac':
        raise ValueError(f'Unexpected audio codec {audio["codec_name"]}')
    payload = source.read_bytes()
    manifest = dict(version=1, format='mp4-v1', source='source.mp4', source_bytes=len(payload),
                    source_sha256=hashlib.sha256(payload).hexdigest(), mock=True,
                    provenance='mock-passthrough', mock_operation=operation,
                    accelerator=gpu['accelerator'], cuda_available=gpu['cuda_available'],
                    codec=video['codec_name'], audio_codec=audio['codec_name'] if audio else None,
                    width=video['width'], height=video['height'],
                    rotation=int(video.get('tags', {}).get('rotate', 0)),
                    duration=float(probe['format']['duration']))
    # The live server builds its own manifest and accepts only source.mp4 in
    # the bundle, so the manifest is kept as local evidence, not uploaded.
    (work / 'manifest.json').write_text(json.dumps(manifest, indent=2))
    bundle = work / 'bundle.zip'
    with zipfile.ZipFile(bundle, 'w', compression=zipfile.ZIP_STORED) as archive:
        archive.write(source, 'source.mp4')
    return dict(status='complete', remote_job=str(work), bundle_bytes=bundle.stat().st_size,
                manifest=manifest)


if __name__ == '__main__':
    try:
        print('NOWAY_RESULT:' + json.dumps(execute(CONFIG)))
    except BaseException as error:
        print('NOWAY_RESULT:' + json.dumps(dict(status='failed', error_type=type(error).__name__,
                                              error=str(error))))
