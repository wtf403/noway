"""One interactive, bounded Colab depth job. No network queue or GPU fallback."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time


def digest(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def atomic_json(path, value):
    temp = path.with_suffix('.tmp.json')
    temp.write_text(json.dumps(value, indent=2) + '\n')
    temp.replace(path)


def run(job, source_root, vda_root, weights_root, work_root):
    if job.get('schema_version') != 1 or job.get('pipeline') != 'vda-depth-v1':
        raise ValueError('Expected schema_version=1, pipeline=vda-depth-v1')
    job_id = job['job_id']
    if not re.fullmatch(r'[A-Za-z0-9_-]{1,80}', job_id):
        raise ValueError('Unsafe job_id')
    source = Path(job['input_path']).resolve(strict=True)
    checkpoint = (weights_root / 'video_depth_anything_vits.pth').resolve(strict=True)
    if not checkpoint.is_relative_to(weights_root.resolve()):
        raise ValueError('Checkpoint must be inside weights root')
    expected = job['checkpoint_sha256']
    if not re.fullmatch('[a-f0-9]{64}', expected) or digest(checkpoint) != expected:
        raise ValueError('Checkpoint SHA256 mismatch')
    destination = Path(job['output_dir']).resolve() / job_id
    destination.parent.mkdir(parents=True, exist_ok=True)
    if destination.exists():
        raise FileExistsError('Refusing to overwrite an existing job result')
    timeout = job.get('timeout_seconds', 1800)
    if type(timeout) is not int or not 1 <= timeout <= 3600:
        raise ValueError('timeout_seconds must be an integer from 1 to 3600')
    started = time.monotonic()
    result = dict(schema_version=1, job_id=job_id, status='failed', pipeline=job['pipeline'])
    # A unique unpublished sibling is copied first; consumers only accept result.status=ready.
    publication = Path(tempfile.mkdtemp(prefix='.' + job_id + '-', dir=destination.parent))
    try:
        import torch
        if not torch.cuda.is_available():
            raise RuntimeError('CUDA GPU required; CPU/mock fallback is disabled')
        gpu = torch.cuda.get_device_name(0)
        profile = job.get('gpu_profile', 't4')
        if profile not in ('t4', 'l4') or profile not in gpu.lower():
            raise RuntimeError(f'Requested {profile}; actual GPU {gpu}')
        result.update(gpu=gpu, gpu_profile=profile, torch_version=torch.__version__,
                      cuda_version=torch.version.cuda)
        work_root.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix=job_id + '-', dir=work_root) as tmp:
            local = Path(tmp)
            clip = local / 'input.mp4'
            shutil.copyfile(source, clip)
            local_weights = local / checkpoint.name
            shutil.copyfile(checkpoint, local_weights)
            if digest(local_weights) != expected:
                raise ValueError('Staged checkpoint hash mismatch')
            source_hash = digest(clip)
            probe = json.loads(subprocess.check_output([
                'ffprobe', '-v', 'error', '-select_streams', 'v:0',
                '-show_entries', 'stream=width,height,r_frame_rate:format=duration',
                '-of', 'json', str(clip)], timeout=30))
            video = probe['streams'][0]
            numerator, denominator = map(float, video['r_frame_rate'].split('/'))
            fps = numerator / denominator
            duration = float(probe['format']['duration'])
            if not (0 < duration <= 15 and 0 < fps <= 30 and
                    0 < max(video['width'], video['height']) <= 1280):
                raise ValueError('Interactive smoke requires <=15s, <=30fps, <=1280px video')
            result.update(converter_sha256=digest(source_root / 'swift/Scripts/build-video-depth.py'),
                          input_duration=duration, input_fps=fps)
            result['vda_revision'] = subprocess.check_output(
                ['git', '-C', str(vda_root), 'rev-parse', 'HEAD'], text=True, timeout=15).strip()
            command = [sys.executable, str(source_root / 'swift/Scripts/build-video-depth.py'),
                       str(clip), '--output', str(local / 'output'), '--device', 'cuda',
                       '--depth-backend', 'vda', '--vda-root', str(vda_root),
                       '--vda-checkpoint', str(local_weights), '--vda-encoder', 'vits',
                       '--vda-mode', 'streaming', '--input-size', '518']
            with (publication / 'worker.log').open('w') as log:
                subprocess.run(command, check=True, stdout=log, stderr=subprocess.STDOUT,
                               timeout=timeout)
            artifacts = local / 'output/input'
            manifest = json.loads((artifacts / 'manifest.json').read_text())
            required = dict(version=1, depthEncoding='uint10_luma_inverse_normalized',
                            depthScaling='luma/1023', colorRange='pc', depthBits=10,
                            metricCalibration=False, sourceSHA256=source_hash)
            if any(manifest.get(k) != v for k, v in required.items()):
                raise ValueError('Converter manifest violates depth-video-v1 contract')
            hashes = {}
            for key in ('source', 'depth'):
                name = manifest[key]
                if not isinstance(name, str) or Path(name).name != name or name.startswith('.'):
                    raise ValueError('Media must use plain adjacent names')
                hashes[name] = digest(artifacts / name)
                shutil.copyfile(artifacts / name, publication / name)
                if digest(publication / name) != hashes[name]:
                    raise ValueError('Publication copy hash mismatch')
            shutil.copyfile(artifacts / 'manifest.json', publication / 'manifest.json')
            result.update(status='ready', scene_format='depth-video-v1',
                          manifest_path='manifest.json', artifacts_sha256=hashes,
                          source_sha256=source_hash, checkpoint_sha256=expected)
    except Exception as error:
        result.update(error_type=type(error).__name__, error=str(error))
    result['elapsed_seconds'] = round(time.monotonic() - started, 3)
    atomic_json(publication / 'result.json', result)
    publication.rename(destination)
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for flag in ('job', 'source-root', 'vda-root', 'weights-root', 'work-root'):
        p.add_argument('--' + flag, type=Path, required=True)
    a = p.parse_args()
    try:
        result = run(json.loads(a.job.read_text()), a.source_root, a.vda_root,
                     a.weights_root, a.work_root)
        print(json.dumps(result, indent=2))
        return 0 if result['status'] == 'ready' else 1
    except Exception as error:
        print(json.dumps(dict(status='failed', error_type=type(error).__name__, error=str(error))))
        return 1


if __name__ == '__main__':
    sys.exit(main())
