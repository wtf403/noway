"""CLI guest entry point. CONFIG is injected by cli_worker; no credentials."""
import base64
import hashlib
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import time
import zipfile


def execute(config):
    root = Path('/content/noway-cli')
    root.mkdir(exist_ok=True)
    job = root / config['job_id']
    job.mkdir(exist_ok=False)
    code = job / 'source'
    code.mkdir()
    with tarfile.open(fileobj=io.BytesIO(base64.b64decode(config['archive'])), mode='r:gz') as archive:
        archive.extractall(code, filter='data')
    upload = job / 'upload.mp4'
    upload.write_bytes(base64.b64decode(config['input']))
    assert hashlib.sha256(upload.read_bytes()).hexdigest() == config['upload_sha256']
    log = (job / 'worker.log').open('w')

    def run(command):
        completed = subprocess.run(command, stdout=log, stderr=subprocess.STDOUT, timeout=1800)
        log.flush()
        if completed.returncode:
            raise RuntimeError(f'Command failed ({completed.returncode}); see worker.log')

    # Preserve the CUDA torch/vision runtime; add only method dependencies.
    run([sys.executable, '-m', 'pip', 'install', '-r',
         str(code / 'backend/model-registry/requirements-comparator.txt'),
         'numpy', 'pillow', 'opencv-python-headless', 'einops', 'easydict', 'tqdm', 'matplotlib'])
    normalized = job / 'normalized'
    command = [sys.executable, str(code / 'backend/processing/normalize_video.py'),
               str(upload), '--output-dir', str(normalized), '--fps', '30',
               '--long-edge', str(config['long_edge'])]
    if config.get('seconds'):
        command += ['--seconds', str(config['seconds'])]
    run(command)
    vda = root / 'vda'
    if not (vda / '.git').exists():
        run(['git', 'clone', 'https://github.com/DepthAnything/Video-Depth-Anything.git', str(vda)])
    run(['git', '-C', str(vda), 'checkout', '--detach',
         '4f5ae23172ba60fd7bc11ef671cca678842c7072'])
    output = job / 'output'
    started = time.monotonic()
    run([sys.executable, str(code / 'backend/model-registry/run-depth-comparator.py'),
         '--method', config['method'], '--repo', str(code), '--input', str(normalized / 'source.mp4'),
         '--output', str(output), '--cache', str(root / 'hf-cache'), '--vda-root', str(vda),
         '--expected-gpu', config.get('expected_gpu', 'T4')])
    elapsed = time.monotonic() - started
    media = output / 'source'
    receipt = json.loads((output / 'comparator-provenance.json').read_text())
    receipt['nvidia_smi'] = subprocess.check_output(['nvidia-smi', '--query-gpu=name,memory.total,driver_version', '--format=csv,noheader'], text=True, timeout=15).strip()
    receipt['artifacts_sha256'] = {path.name: hashlib.sha256(path.read_bytes()).hexdigest() for path in media.iterdir() if path.is_file()}
    receipt.update(upload_sha256=config['upload_sha256'], staging='direct-pinned-huggingface',
                   drive_persistence=False, normalization=json.loads((normalized / 'normalization.json').read_text()),
                   controller_wall_seconds=elapsed)
    (media / 'result.json').write_text(json.dumps(receipt, indent=2))
    bundle = job / 'bundle.zip'
    with zipfile.ZipFile(bundle, 'w', compression=zipfile.ZIP_STORED) as archive:
        for path in media.iterdir():
            if path.is_file() and not path.name.startswith('.'):
                archive.write(path, path.name)
    log.close()
    return dict(status='complete', remote_job=str(job), bundle_bytes=bundle.stat().st_size,
                receipt=receipt)


if __name__ == '__main__':
    try:
        print('NOWAY_RESULT:' + json.dumps(execute(CONFIG)))
    except BaseException as error:
        print('NOWAY_RESULT:' + json.dumps(dict(status='failed', error_type=type(error).__name__,
                                              error=str(error))))
