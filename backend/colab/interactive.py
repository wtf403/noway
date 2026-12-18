"""One backend lease in an active notebook; returns on empty queue or completion."""
import hashlib
import json
from pathlib import Path
import tempfile
import threading
from urllib.parse import urljoin, urlsplit
import zipfile

import requests
from worker import run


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
    import re
    if not re.fullmatch(r'[A-Za-z0-9_-]{1,80}', job_id):
        raise ValueError('Invalid backend job ID')
    endpoint = '/v1/worker/jobs/' + job_id
    stopped, lost = threading.Event(), threading.Event()

    def heartbeat():
        # Separate session: requests.Session is not shared across threads.
        with requests.Session() as client:
            client.headers['Authorization'] = 'Bearer ' + token
            while not stopped.wait(120):
                try:
                    response = client.post(base_url.rstrip('/') + endpoint + '/heartbeat',
                        json={'lease_token': lease_token, 'progress': 0.1},
                        timeout=(15, 30), allow_redirects=False)
                    if response.status_code not in (200, 204):
                        lost.set()
                        return
                except requests.RequestException:
                    lost.set()
                    return

    thread = threading.Thread(target=heartbeat, daemon=True)
    thread.start()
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
            if lost.is_set():
                raise RuntimeError('Lease lost before inference')
            job = dict(schema_version=1, job_id=job_id, pipeline='vda-depth-v1',
                input_path=str(clip), output_dir=str(local / 'result'),
                gpu_profile=gpu_profile, checkpoint_sha256=checkpoint_sha256)
            result = run(job, source_root, vda_root, weights_root, local / 'compute')
            if result['status'] != 'ready':
                raise RuntimeError('Inference failed: ' + result.get('error_type', 'unknown'))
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
        thread.join(timeout=35)
        session.close()
