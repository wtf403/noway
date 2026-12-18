"""Bounded local controller: one backend lease -> authorized colab CLI -> ZIP result."""
import argparse
import base64
import hashlib
import io
import json
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import threading
from urllib.parse import urljoin, urlsplit

import requests


def progress_from_log(path, fraction):
    """Latest ``<label> depth N/M`` line in a converter log, mapped to 0…1."""
    if not path.is_file():
        return None
    value = None
    for line in path.read_text(errors='replace').splitlines():
        match = re.search(r'depth (\d+)/(\d+)', line)
        if match and int(match.group(2)) > 0:
            value = fraction * min(1.0, int(match.group(1)) / int(match.group(2)))
    return value


def archive_source(repo):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode='w:gz') as archive:
        files = [repo / 'swift/Scripts/build-video-depth.py',
                 repo / 'backend/processing/normalize_video.py',
                 repo / 'backend/model-registry/run-depth-comparator.py',
                 repo / 'backend/model-registry/requirements-comparator.txt']
        files += sorted((repo / 'swift/converter/spatial_converter').glob('*.py'))
        for path in files:
            archive.add(path, arcname=str(path.relative_to(repo)))
    return base64.b64encode(buffer.getvalue()).decode()


def remote_execute(session, script, directory, label, timeout=2100):
    path = directory / (label + '.py')
    path.write_text(script)
    process = subprocess.run(['colab', 'exec', '-s', session, '-f', str(path),
                              '--timeout', str(timeout - 30)], capture_output=True,
                             text=True, timeout=timeout)
    (directory / (label + '.log')).write_text(process.stdout + '\n' + process.stderr)
    if process.returncode:
        raise RuntimeError(f'colab {label} failed; see saved log')
    return process.stdout


def run_one(args):
    token = args.token_file.read_text().strip()
    origin = urlsplit(args.backend)
    if origin.scheme != 'https' and not (origin.scheme == 'http' and origin.hostname in ('localhost', '127.0.0.1')):
        raise ValueError('Backend requires HTTPS or local loopback HTTP')
    client = requests.Session()
    client.headers['Authorization'] = 'Bearer ' + token

    def request(method, path, **kwargs):
        url = urljoin(args.backend, path)
        target = urlsplit(url)
        if (target.scheme, target.netloc) != (origin.scheme, origin.netloc):
            raise ValueError('Backend source must use same origin')
        response = client.request(method, url, timeout=(15, 180), allow_redirects=False, **kwargs)
        if response.status_code not in (200, 201, 202, 204):
            raise RuntimeError(f'Worker API HTTP {response.status_code}')
        return response

    pipeline = {'vda-small': 'vda-depth-v1', 'dav2-small': 'dav2-depth-v1'}[args.method]
    claim = request('POST', '/v1/worker/claim', json=dict(worker_id='colab-cli-bounded',
                     formats=['depth-video-v1'], pipelines=[pipeline]))
    if claim.status_code == 204:
        client.close()
        return {'status': 'idle'}
    lease = claim.json()
    job_id = lease['job_id']
    expected_job_id = getattr(args, 'expected_job_id', None)
    if expected_job_id and job_id != expected_job_id:
        client.close()
        raise RuntimeError(f'Claimed different job {job_id}; no processing, heartbeat or fail sent; lease will expire')
    import re
    if not re.fullmatch('[A-Za-z0-9_-]{1,80}', job_id):
        raise ValueError('Unsafe job ID')
    endpoint = '/v1/worker/jobs/' + job_id
    stopped, lost = threading.Event(), threading.Event()
    directory = args.evidence / job_id
    directory.mkdir(parents=True, exist_ok=False)
    reported = [0.0]

    def report(client, value):
        value = round(min(max(value, 0.0), 0.999), 3)
        if value <= reported[0]:
            return True
        reported[0] = value
        try:
            response = client.post(args.backend.rstrip('/') + endpoint + '/heartbeat',
                json=dict(lease_token=lease['lease_token'], progress=value),
                timeout=(15, 30), allow_redirects=False)
        except requests.RequestException:
            return False
        return response.status_code in (200, 204)

    def heartbeat():
        with requests.Session() as heartbeat_client:
            heartbeat_client.headers['Authorization'] = 'Bearer ' + token
            while not stopped.wait(120):
                if not report(heartbeat_client, reported[0]):
                    lost.set()
                    break
    thread = threading.Thread(target=heartbeat, daemon=True)
    thread.start()
    progress_client = requests.Session()
    progress_client.headers['Authorization'] = 'Bearer ' + token

    def progress(value):
        if not report(progress_client, value):
            lost.set()

    def watch_log():
        # The guest log is written by the Colab execution and read back here.
        path = directory / 'run.log'
        while not stopped.wait(5):
            value = progress_from_log(path, 0.9)
            if value is not None:
                progress(value)

    watcher = threading.Thread(target=watch_log, daemon=True)
    try:
        source = lease['source']
        if source['size'] > 32 * 1024 * 1024:
            raise ValueError('CLI smoke upload exceeds 32 MiB transfer limit')
        response = request('GET', source['url'], headers={'X-Lease-Token': lease['lease_token']})
        payload = response.content
        fingerprint = hashlib.sha256(payload).hexdigest()
        if len(payload) != source['size'] or fingerprint != source['sha256']:
            raise ValueError('Downloaded source hash/size mismatch')
        progress(0.05)
        config = dict(job_id=job_id, input=base64.b64encode(payload).decode(), upload_sha256=fingerprint,
                      archive=archive_source(args.repo), method=args.method, seconds=args.seconds,
                      long_edge=args.long_edge, expected_gpu=args.gpu)
        guest = Path(__file__).with_name('remote_job.py').read_text()
        script = 'CONFIG = ' + repr(config) + '\n' + guest
        watcher.start()
        output = remote_execute(args.session, script, directory, 'run')
        stopped.set()
        watcher.join(timeout=5)
        # Remove the uploaded source from the generated transient program after execution.
        (directory / 'run.py').unlink()
        lines = [line.removeprefix('NOWAY_RESULT:') for line in output.splitlines() if line.startswith('NOWAY_RESULT:')]
        if len(lines) != 1:
            raise RuntimeError('No unambiguous guest receipt; see run.log')
        receipt = json.loads(lines[0])
        (directory / 'remote-receipt.json').write_text(json.dumps(receipt, indent=2))
        if receipt['status'] != 'complete':
            # Fetch the bounded diagnostic log, never credentials.
            script = 'from pathlib import Path\nprint(Path(' + repr('/content/noway-cli/' + job_id + '/worker.log') + ').read_text()[-30000:])\n'
            remote_execute(args.session, script, directory, 'diagnostic', timeout=120)
            raise RuntimeError('Guest pipeline failed; see diagnostic.log')
        progress(0.95)
        remote = receipt['remote_job']
        script = 'import base64\nfrom pathlib import Path\nprint("NOWAY_BUNDLE:" + base64.b64encode(Path(' + repr(remote + '/bundle.zip') + ').read_bytes()).decode())\n'
        output = remote_execute(args.session, script, directory, 'fetch', timeout=180)
        encoded = [line[len('NOWAY_BUNDLE:'):] for line in output.splitlines() if line.startswith('NOWAY_BUNDLE:')]
        if len(encoded) != 1:
            raise RuntimeError('No unambiguous bundle returned')
        bundle = directory / 'bundle.zip'
        bundle.write_bytes(base64.b64decode(encoded[0], validate=True))
        (directory / 'fetch.log').unlink()
        if bundle.stat().st_size != receipt['bundle_bytes']:
            raise ValueError('Bundle size mismatch')
        if lost.is_set():
            raise RuntimeError('Lease lost; result not uploaded')
        with bundle.open('rb') as stream:
            result = request('POST', endpoint + '/result', data={'lease_token': lease['lease_token']},
                             files={'bundle': ('bundle.zip', stream, 'application/zip')}).json()
        (directory / 'backend-result.json').write_text(json.dumps(result, indent=2))
        return result
    except BaseException as error:
        if not lost.is_set():
            try:
                request('POST', endpoint + '/fail', json={'lease_token': lease['lease_token'], 'error': type(error).__name__})
            except Exception:
                pass
        raise
    finally:
        stopped.set()
        watcher.join(timeout=5)
        progress_client.close()
        thread.join(timeout=35)
        client.close()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--backend', default='http://127.0.0.1:8001')
    p.add_argument('--token-file', type=Path, required=True)
    p.add_argument('--expected-job-id')
    p.add_argument('--session', default='noway-depth-t4')
    p.add_argument('--repo', type=Path, default=Path(__file__).resolve().parents[2])
    p.add_argument('--method', choices=['vda-small', 'dav2-small'], default='vda-small')
    p.add_argument('--gpu', choices=['T4', 'L4'], default='T4')
    p.add_argument('--seconds', type=float)
    p.add_argument('--long-edge', type=int, default=480)
    p.add_argument('--evidence', type=Path, default=Path(__file__).with_name('evidence') / 'requests')
    a = p.parse_args()
    print(json.dumps(run_one(a), indent=2))


if __name__ == '__main__':
    main()
