#!/usr/bin/env python3
"""Exercise real HTTP transport with existing artifacts; does not run inference."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urljoin
import uuid
import zipfile

import httpx

ROOT = Path(__file__).resolve().parents[2]


def sha(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(chunk)
    return value.hexdigest()


def roundtrip(asset, evidence):
    evidence.mkdir(parents=True, exist_ok=False)
    asset = asset.resolve()
    manifest_name = 'manifest.json' if (asset / 'manifest.json').exists() else 'sequence.json'
    manifest_bytes = (asset / manifest_name).read_bytes()
    manifest = json.loads(manifest_bytes)
    fmt = 'depth-video-v1' if manifest_name == 'manifest.json' else 'splat-video-v1'
    references = [manifest[key] for key in ('source', 'video', 'depth', 'foregroundAlpha', 'background', 'backgroundDepth') if key in manifest]
    references += [frame['file'] for frame in manifest.get('frames', [])]
    if any(not isinstance(name, str) or Path(name).name != name or name.startswith('.') for name in references):
        raise ValueError('Only adjacent artifact names may be replayed')
    source_name = manifest.get('source') or manifest['video']
    added_source_hash = 'sourceSHA256' not in manifest
    if added_source_hash:
        # Older splat fixtures predate the external publication hash gate.
        # Author the required metadata in the submitted copy, never the fixture.
        manifest['sourceSHA256'] = sha(asset / source_name)
        manifest_bytes = (json.dumps(manifest, indent=2) + '\n').encode()
    report = dict(execution='HTTP artifact replay; no new model inference',
                  fixture=str(asset.relative_to(ROOT)) if asset.is_relative_to(ROOT) else str(asset),
                  scene_format=fmt, completed=False,
                  added_source_hash_in_submitted_manifest=added_source_hash,
                  original_manifest_sha256=sha(asset / manifest_name))
    token = secrets.token_urlsafe(32)
    with tempfile.TemporaryDirectory(prefix='noway-http-') as tmp:
        state = Path(tmp)
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        origin = f'http://127.0.0.1:{port}'
        env = dict(os.environ, NOWAY_PROCESSING_MODE='external', NOWAY_WORKER_TOKEN=token,
                   NOWAY_STATE_DIR=str(state / 'state'), NOWAY_CORS_ORIGINS='http://127.0.0.1:8766')
        with (evidence / 'server.log').open('w') as log:
            server = subprocess.Popen([sys.executable, '-m', 'app', '--host', '127.0.0.1', '--port', str(port)],
                                      cwd=ROOT / 'backend', env=env, stdout=log, stderr=subprocess.STDOUT)
            try:
                with httpx.Client(base_url=origin, timeout=180, follow_redirects=False) as client:
                    for _ in range(100):
                        if server.poll() is not None:
                            raise RuntimeError('Isolated backend exited before readiness')
                        try:
                            health = client.get('/health')
                            if health.status_code == 200:
                                break
                        except httpx.ConnectError:
                            pass
                        time.sleep(.1)
                    else:
                        raise RuntimeError('Backend readiness timed out')
                    assert health.json() == {'status': 'ok', 'mode': 'external'}
                    with (asset / source_name).open('rb') as stream:
                        submitted = client.post('/v1/jobs', data={'format': fmt, 'city': 'HTTP replay', 'client_id': str(uuid.uuid4())},
                                                files={'video': ('source.mp4', stream, 'video/mp4')})
                    assert submitted.status_code == 201, submitted.text
                    job_id = submitted.json()['id']
                    auth = {'Authorization': 'Bearer ' + token}
                    claim = client.post('/v1/worker/claim', headers=auth, json={'worker_id': 'http-fixture-replay', 'formats': [fmt]})
                    assert claim.status_code == 200, claim.text
                    lease = claim.json()
                    assert lease['job_id'] == job_id
                    downloaded = state / 'downloaded-source.mp4'
                    with client.stream('GET', lease['source']['url'], headers=dict(auth, **{'X-Lease-Token': lease['lease_token']})) as response:
                        assert response.status_code == 200
                        with downloaded.open('wb') as stream:
                            for chunk in response.iter_bytes():
                                stream.write(chunk)
                    assert sha(downloaded) == sha(asset / source_name) == lease['source']['sha256']
                    endpoint = f'/v1/worker/jobs/{job_id}'
                    heartbeat = client.post(endpoint + '/heartbeat', headers=auth, json={'lease_token': lease['lease_token'], 'progress': .5})
                    assert heartbeat.status_code == 200
                    bundle = state / 'result.zip'
                    with zipfile.ZipFile(bundle, 'w', compression=zipfile.ZIP_STORED) as archive:
                        archive.writestr(manifest_name, manifest_bytes)
                        for name in references:
                            archive.write(asset / name, name)
                        archive.writestr('result.json', json.dumps({'execution': report['execution'], 'pipeline': 'existing-artifact-replay', 'gpu_inference': False}))
                    started = time.monotonic()
                    with bundle.open('rb') as stream:
                        published = client.post(endpoint + '/result', headers=auth,
                                                data={'lease_token': lease['lease_token']},
                                                files={'bundle': ('result.zip', stream, 'application/zip')})
                    assert published.status_code == 200, published.text
                    ready = published.json()
                    assert ready['status'] == 'ready' and ready['scene']['is_mock'] is False
                    # is_mock describes serving mode, not proof of GPU execution.
                    scene = ready['scene']
                    response = client.get(scene['manifest_url'], headers={'Origin': 'http://127.0.0.1:8766'})
                    assert response.status_code == 200
                    assert response.headers['access-control-allow-origin'] == 'http://127.0.0.1:8766'
                    assert response.json() == manifest
                    hashes = {}
                    for name in [manifest_name] + references:
                        url = urljoin(scene['manifest_url'], name)
                        value = hashlib.sha256()
                        with client.stream('GET', url) as response:
                            assert response.status_code == 200
                            for chunk in response.iter_bytes():
                                value.update(chunk)
                        expected_hash = hashlib.sha256(manifest_bytes).hexdigest() if name == manifest_name else sha(asset / name)
                        assert value.hexdigest() == expected_hash
                        hashes[name] = value.hexdigest()
                    ranged = client.get(scene['source_url'], headers={'Range': 'bytes=0-31'})
                    assert ranged.status_code == 206 and len(ranged.content) == 32
                    stale = client.post(endpoint + '/heartbeat', headers=auth, json={'lease_token': lease['lease_token'], 'progress': .9})
                    assert stale.status_code == 409
                    receipt_url = urljoin(scene['manifest_url'], 'receipt.json')
                    receipt = client.get(receipt_url)
                    assert receipt.status_code == 200
                    assert receipt.json()['original_upload_sha256'] == sha(asset / source_name)
                    report.update(completed=True, job_id=job_id, scene=scene,
                                  publication_validation_seconds=round(time.monotonic() - started, 3),
                                  hashes=hashes, source_upload_sha256=sha(asset / source_name),
                                  source_download_verified=True, served_bundle_hashes_verified=True,
                                  range_status=ranged.status_code, stale_lease_status=stale.status_code,
                                  cors_origin='http://127.0.0.1:8766', receipt=receipt.json(),
                                  preview_deep_link='http://127.0.0.1:8766/?manifest=' + origin + scene['manifest_url'],
                                  limitations=['Isolated replay server stops after verification; preview deep link is historical.',
                                               'Existing fixture transport only; GPU inference and visual quality are not established.'])
            finally:
                server.terminate()
                try:
                    server.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    server.kill()
                    server.wait()
                (evidence / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--asset-dir', type=Path, required=True)
    parser.add_argument('--evidence-dir', type=Path, required=True)
    args = parser.parse_args()
    result = roundtrip(args.asset_dir, args.evidence_dir)
    print(json.dumps({key: result[key] for key in ('execution', 'completed', 'job_id', 'source_download_verified', 'served_bundle_hashes_verified')}, indent=2))
