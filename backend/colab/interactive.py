"""One backend lease in an active notebook; returns on empty queue or completion."""
import hashlib
import json
from pathlib import Path
import re
import tempfile
import threading
import time
from urllib.parse import urljoin, urlsplit
import zipfile

import requests
from worker import run


def _progress_from_line(line, fraction):
    """Map a converter log line to 0…1 progress, or None when it says nothing.

    The converter prints ``<label> depth 40/120`` per frame; everything after
    inference (range pooling, depth encode, verification, upload) is covered by
    ``fraction`` so the bar never finishes before the result is stored.
    """
    match = re.search(r'depth (\d+)/(\d+)', line)
    if not match:
        return None
    done, total = int(match.group(1)), int(match.group(2))
    if total <= 0:
        return None
    return fraction * min(1.0, done / total)


def process_one(base_url, token, worker_id, source_root, vda_root, weights_root,
                checkpoint_sha256, gpu_profile='t4', work_root=Path('/content/noway-work')):
    if urlsplit(base_url).scheme != 'https':
        raise ValueError('Public backend requires HTTPS')
    origin = urlsplit(base_url)
    session = requests.Session()
    session.headers['Authorization'] = 'Bearer ' + token

    def request(method, path, **kwargs):
        url = urljoin(base_url.rstrip('/') + '/', path)
        target = urlsplit(url)
        if (target.scheme, target.netloc) != (origin.scheme, origin.netloc):
            raise ValueError('Worker URLs must have the backend origin')
        response = session.request(method, url, timeout=(15, 120), allow_redirects=False, **kwargs)
        if response.status_code not in (200, 201, 202, 204):
            # Never include response bodies/URLs that could contain credentials.
            raise RuntimeError(f'Worker API HTTP {response.status_code}')
        return response

    claim = request('POST', '/v1/worker/claim', json={
        'worker_id': worker_id, 'formats': ['depth-video-v1'], 'pipelines': ['vda-depth-v1']})
    if claim.status_code == 204:
        session.close()
        return {'status': 'idle'}
    lease = claim.json()
    job_id, lease_token = lease['job_id'], lease['lease_token']
    if not re.fullmatch(r'[A-Za-z0-9_-]{1,80}', job_id):
        raise ValueError('Invalid backend job ID')
    endpoint = '/v1/worker/jobs/' + job_id
    stopped, lost = threading.Event(), threading.Event()
    # Highest progress reported so far; the server only ever takes the max.
    reported = [0.0]

    def report(client, value):
        value = round(min(max(value, 0.0), 0.999), 3)
        if value <= reported[0]:
            return True
        reported[0] = value
        try:
            response = client.post(base_url.rstrip('/') + endpoint + '/heartbeat',
                json={'lease_token': lease_token, 'progress': value},
                timeout=(15, 30), allow_redirects=False)
        except requests.RequestException:
            return False
        return response.status_code in (200, 204)

    def heartbeat():
        # Separate session: requests.Session is not shared across threads.
        with requests.Session() as client:
            client.headers['Authorization'] = 'Bearer ' + token
            while not stopped.wait(120):
                if not report(client, reported[0]):
                    lost.set()
                    return

    thread = threading.Thread(target=heartbeat, daemon=True)
    thread.start()
    progress_client = requests.Session()
    progress_client.headers['Authorization'] = 'Bearer ' + token

    def progress(value):
        if not report(progress_client, value):
            lost.set()

    def watch_log(path):
        """Follow the converter log while inference runs and report progress."""
        while not stopped.is_set():
            if path.is_file():
                with path.open() as stream:
                    for line in stream:
                        value = _progress_from_line(line, 0.9)
                        if value is not None:
                            progress(value)
                        if stopped.is_set():
                            return
            stopped.wait(2)

    watcher = None
    try:
        work_root.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='lease-', dir=work_root) as tmp:
            local = Path(tmp)
            clip = local / 'source.mp4'
            source = lease['source']
            response = request('GET', source['url'], headers={'X-Lease-Token': lease_token}, stream=True)
            sha, size = hashlib.sha256(), 0
            try:
                with clip.open('wb') as stream:
                    for chunk in response.iter_content(1024 * 1024):
                        size += len(chunk)
                        if size > source['size']:
                            raise ValueError('Source exceeds claimed size')
                        stream.write(chunk)
                        sha.update(chunk)
            finally:
                response.close()
            if size != source['size'] or sha.hexdigest() != source['sha256']:
                raise ValueError('Downloaded source hash/size mismatch')
            progress(0.05)
            if lost.is_set():
                raise RuntimeError('Lease lost before inference')
            job = dict(schema_version=1, job_id=job_id, pipeline='vda-depth-v1',
                input_path=str(clip), output_dir=str(local / 'result'),
                gpu_profile=gpu_profile, checkpoint_sha256=checkpoint_sha256)
            watcher = threading.Thread(target=watch_log, args=(local / 'result' / job_id / 'worker.log',), daemon=True)
            watcher.start()
            result = run(job, source_root, vda_root, weights_root, local / 'compute')
            stopped.set()
            if watcher:
                watcher.join(timeout=5)
            if result['status'] != 'ready':
                raise RuntimeError('Inference failed: ' + result.get('error_type', 'unknown'))
            progress(0.95)
            if lost.is_set():
                raise RuntimeError('Lease lost; result not uploaded')
            output = local / 'result' / job_id
            bundle = local / 'bundle.zip'
            manifest = json.loads((output / 'manifest.json').read_text())
            with zipfile.ZipFile(bundle, 'w', compression=zipfile.ZIP_STORED) as archive:
                for name in ('manifest.json', manifest['source'], manifest['depth']):
                    archive.write(output / name, arcname=name)
            with bundle.open('rb') as stream:
                request('POST', endpoint + '/result', data={'lease_token': lease_token},
                        files={'bundle': ('bundle.zip', stream, 'application/zip')})
            return result
    except BaseException as error:
        if not lost.is_set():
            try:
                request('POST', endpoint + '/fail', json={
                    'lease_token': lease_token, 'error': type(error).__name__})
            except Exception:
                pass
        raise
    finally:
        stopped.set()
        if watcher:
            watcher.join(timeout=5)
        progress_client.close()
        thread.join(timeout=35)
        session.close()
