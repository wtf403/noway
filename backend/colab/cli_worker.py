"""Bounded local controller: one backend lease -> authorized colab CLI -> ZIP result."""
import argparse
import base64
from datetime import datetime, timezone
import hashlib
import io
import json
import math
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile
import threading
import time
from urllib.parse import urljoin, urlsplit

import requests


def heartbeat_interval(lease, override=None):
    """Seconds between heartbeats: a third of the lease left, capped at two minutes."""
    if override is not None:
        if not math.isfinite(override) or override <= 0:
            raise ValueError('heartbeat interval must be a finite positive number')
        return override
    # Re-sending unchanged progress must still refresh the lease. Derive the
    # cadence from the server's expiry because the lease length is configurable.
    expiry = lease.get('lease_expires_at')
    try:
        remaining = datetime.fromisoformat(expiry).timestamp() - time.time()
    except (TypeError, ValueError):
        remaining = 900
    return max(5.0, min(120.0, remaining / 3))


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


def official_runtime_execute(args, script, directory, label):
    """Run one script on a confirmed official T4 runtime through its proxy.

    The official T4 record has no local CLI session, so ``colab exec`` cannot
    address it. This binds the same private receipt the CLI itself verifies and
    executes on the runtime proxy. Proxy URL/token stay in memory and are
    never written to the evidence directory.
    """
    import sys
    src = str(getattr(args, 'colab_src', '') or '')
    if src and src not in sys.path:
        sys.path.insert(0, src)
    from colab.commands import official_drive_target as official
    from colab.runtime import ColabRuntime

    request_id = getattr(args, 'request_id', None)
    if not request_id:
        raise ValueError('Official runtime mode requires --request-id')
    account = getattr(args, 'account', None)
    if not account:
        raise ValueError('Official runtime mode requires --account')
    target = official.resolve(account, request_id, args.gpu, 'STANDARD')
    (directory / (label + '-runtime.json')).write_text(json.dumps(target.receipt(), indent=2))
    runtime = ColabRuntime(target.base, target.token)
    try:
        output = runtime.execute_code(script)
    finally:
        runtime.stop(shutdown_kernel=False)
    text = []
    for item in output:
        if item.get('output_type') == 'stream':
            text.append(item.get('text', ''))
        elif item.get('output_type') == 'error':
            text.append('\n'.join(item.get('traceback', [])))
    result = ''.join(text)
    (directory / (label + '.log')).write_text(result)
    return result


def execute_remote(args, script, directory, label, timeout=2100):
    if getattr(args, 'request_id', None):
        return official_runtime_execute(args, script, directory, label)
    return remote_execute(args.session, script, directory, label, timeout=timeout)


def stage_upload(args, payload, fingerprint, directory, chunk_bytes=6 * 1024 * 1024):
    """Write the clip to the runtime in chunks instead of one huge script.

    The guest kernel persists across ``execute_code`` calls on one runtime, so
    an iPhone-sized upload no longer has to fit in a single embedded literal.
    Returns the remote path, verified against the downloaded source hash.
    """
    path = f"/content/noway-cli/staging-{fingerprint[:12]}/upload.mp4"
    execute_remote(args, 'from pathlib import Path\n'
                   f'p = Path({path!r})\np.parent.mkdir(parents=True, exist_ok=True)\n'
                   'p.write_bytes(b"")\nprint("NOWAY_STAGED:0")\n', directory, 'stage-0')
    for offset in range(0, len(payload), chunk_bytes):
        chunk = base64.b64encode(payload[offset:offset + chunk_bytes]).decode()
        written = min(offset + chunk_bytes, len(payload))
        execute_remote(args, 'import base64\nfrom pathlib import Path\n'
                       f'with Path({path!r}).open("ab") as stream:\n'
                       f'    stream.write(base64.b64decode({chunk!r}))\n'
                       f'print("NOWAY_STAGED:{written}")\n', directory, f'stage-{written}')
    output = execute_remote(args, 'import hashlib\nfrom pathlib import Path\n'
                            f'p = Path({path!r})\n'
                            'print("NOWAY_SHA:" + hashlib.sha256(p.read_bytes()).hexdigest())\n',
                            directory, 'stage-verify')
    if 'NOWAY_SHA:' + fingerprint not in output:
        raise ValueError('Staged upload hash mismatch')
    return path


def allocate_for_job(args, job_id, provider, directory):
    """Acquire this job's single runtime, persisted by request id across crashes."""
    import runtime_pool
    store = runtime_pool.RequestStore(Path(directory) / 'requests')
    locks = Path(directory) / 'locks'
    target, record = runtime_pool.acquire_runtime(job_id, store, locks, provider)
    args.request_id = record['request_id']
    args.account = provider.account
    return target, record


def release_runtime(provider, target, keep=False):
    """Release an owned runtime unless explicitly kept; never raises on cleanup."""
    if keep or target is None:
        return None
    try:
        provider.release(target)
        return 'released'
    except Exception as error:
        return f'release-failed:{type(error).__name__}'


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

    mock_mp4 = getattr(args, 'mock_mp4', False)
    pipeline = ('mp4-passthrough-v1' if mock_mp4 else
                {'vda-small': 'vda-depth-v1', 'dav2-small': 'dav2-depth-v1'}[args.method])
    claimed_format = 'mp4-v1' if mock_mp4 else 'depth-video-v1'
    claim_body = dict(worker_id='colab-cli-bounded', formats=[claimed_format], pipelines=[pipeline])
    expected_job_id = getattr(args, 'expected_job_id', None)
    if expected_job_id:
        # Ask the server for this exact job so a different FIFO job is never
        # claimed and then abandoned with an expiring lease.
        claim_body['job_id'] = expected_job_id
    claim = request('POST', '/v1/worker/claim', json=claim_body)
    if claim.status_code == 204:
        client.close()
        return {'status': 'idle'}
    lease = claim.json()
    job_id = lease['job_id']
    interval = heartbeat_interval(lease, getattr(args, 'heartbeat_seconds', None))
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
    send_lock = threading.Lock()

    def send_heartbeat(client, value):
        # Always send: the lease expires if the worker stays silent, even when
        # progress has not moved since the previous heartbeat.
        try:
            response = client.post(args.backend.rstrip('/') + endpoint + '/heartbeat',
                json=dict(lease_token=lease['lease_token'], progress=value),
                timeout=(15, 30), allow_redirects=False)
        except requests.RequestException:
            return False
        return response.status_code in (200, 204)

    def report(client, value=None):
        value = round(min(max(reported[0] if value is None else value, 0.0), 0.999), 3)
        with send_lock:
            reported[0] = max(reported[0], value)
            return send_heartbeat(client, reported[0])

    def heartbeat():
        with requests.Session() as heartbeat_client:
            heartbeat_client.headers['Authorization'] = 'Bearer ' + token
            while not stopped.wait(interval):
                if not report(heartbeat_client):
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
        response = request('GET', source['url'], headers={'X-Lease-Token': lease['lease_token']})
        payload = response.content
        fingerprint = hashlib.sha256(payload).hexdigest()
        if len(payload) != source['size'] or fingerprint != source['sha256']:
            raise ValueError('Downloaded source hash/size mismatch')
        progress(0.05)
        # Stage the clip in chunks when the runtime proxy is used, so a real
        # phone-sized upload is not embedded in one script literal.
        staged = stage_upload(args, payload, fingerprint, directory) if mock_mp4 and getattr(args, 'request_id', None) else None
        config = dict(job_id=job_id,
                      input=None if staged else base64.b64encode(payload).decode(),
                      upload_path=staged, upload_sha256=fingerprint,
                      archive=None if mock_mp4 else archive_source(args.repo), method=args.method,
                      seconds=args.seconds, long_edge=args.long_edge, expected_gpu=args.gpu,
                      passthrough=getattr(args, 'passthrough', False))
        guest = Path(__file__).with_name('remote_mock_mp4.py' if mock_mp4 else 'remote_job.py').read_text()
        script = 'CONFIG = ' + repr(config) + '\n' + guest
        watcher.start()
        output = execute_remote(args, script, directory, 'run')
        stopped.set()
        watcher.join(timeout=5)
        # Remove the uploaded source from the generated transient program after execution.
        (directory / 'run.py').unlink(missing_ok=True)
        lines = [line.removeprefix('NOWAY_RESULT:') for line in output.splitlines() if line.startswith('NOWAY_RESULT:')]
        if len(lines) != 1:
            raise RuntimeError('No unambiguous guest receipt; see run.log')
        receipt = json.loads(lines[0])
        (directory / 'remote-receipt.json').write_text(json.dumps(receipt, indent=2))
        if receipt['status'] != 'complete':
            # Fetch the bounded diagnostic log, never credentials.
            script = 'from pathlib import Path\nprint(Path(' + repr('/content/noway-cli/' + job_id + '/worker.log') + ').read_text()[-30000:])\n'
            execute_remote(args, script, directory, 'diagnostic', timeout=120)
            raise RuntimeError('Guest pipeline failed; see diagnostic.log')
        progress(0.95)
        remote = receipt['remote_job']
        script = 'import base64\nfrom pathlib import Path\nprint("NOWAY_BUNDLE:" + base64.b64encode(Path(' + repr(remote + '/bundle.zip') + ').read_bytes()).decode())\n'
        output = execute_remote(args, script, directory, 'fetch', timeout=180)
        encoded = [line[len('NOWAY_BUNDLE:'):] for line in output.splitlines() if line.startswith('NOWAY_BUNDLE:')]
        if len(encoded) != 1:
            raise RuntimeError('No unambiguous bundle returned')
        bundle = directory / 'bundle.zip'
        bundle.write_bytes(base64.b64decode(encoded[0], validate=True))
        (directory / 'fetch.log').unlink(missing_ok=True)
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
        if watcher.is_alive():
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
    p.add_argument('--request-id',
                   help='confirmed official runtime request; selects the runtime-proxy executor')
    p.add_argument('--account', help='Google account that owns the official runtime')
    p.add_argument('--colab-src', default=None,
                   help='directory containing the colab CLI package for proxy mode')
    p.add_argument('--repo', type=Path,
                   help='Noway checkout for spatial source archiving (defaults to the checkout above this file)')
    p.add_argument('--method', choices=['vda-small', 'dav2-small'], default='vda-small')
    p.add_argument('--mock-mp4', action='store_true',
                   help='claim mp4-v1 and publish an explicitly mock transcoded MP4 (no inference)')
    p.add_argument('--passthrough', action='store_true',
                   help='with --mock-mp4: return the original MP4 unchanged (matches the live server contract)')
    p.add_argument('--gpu', choices=['T4', 'L4'], default='T4')
    p.add_argument('--seconds', type=float)
    p.add_argument('--long-edge', type=int, default=480)
    p.add_argument('--heartbeat-seconds', type=float,
                   help='override the interval derived from the lease expiry')
    p.add_argument('--evidence', type=Path, default=Path(__file__).with_name('evidence') / 'requests')
    a = p.parse_args()
    if a.repo is None:
        parents = Path(__file__).resolve().parents
        if len(parents) < 3:
            p.error('--repo is required when the controller is not inside a Noway checkout')
        a.repo = parents[2]
    print(json.dumps(run_one(a), indent=2))


if __name__ == '__main__':
    main()
