"""CPU protocol checks; independent of live CUDA E2E evidence."""
import argparse
import ast
import base64
from datetime import datetime, timedelta, timezone
import io
from pathlib import Path
import tarfile
import tempfile
import threading
import time
import unittest
from unittest.mock import MagicMock, Mock, patch

import cli_worker

CLIP_BYTES = (Path(__file__).resolve().parents[2] / 'outputs/video-orchestration/normalized-smoke/source.mp4').read_bytes()


class ControllerTests(unittest.TestCase):
    def test_heartbeat_interval_derived_from_lease(self):
        expiry = datetime.now(timezone.utc) + timedelta(seconds=900)
        lease = dict(lease_expires_at=expiry.isoformat())
        self.assertAlmostEqual(cli_worker.heartbeat_interval(lease), 120, delta=2)
        short = dict(lease_expires_at=(datetime.now(timezone.utc) + timedelta(seconds=30)).isoformat())
        self.assertAlmostEqual(cli_worker.heartbeat_interval(short), 10, delta=2)
        self.assertEqual(cli_worker.heartbeat_interval(lease, override=7), 7)
        for bad in (0, -1, float('nan'), float('inf')):
            with self.assertRaises(ValueError):
                cli_worker.heartbeat_interval(lease, override=bad)

    def test_archive_has_complete_minimal_converter(self):
        repo = Path(__file__).resolve().parents[2]
        if not (repo / 'swift/Scripts/build-video-depth.py').is_file():
            # Spatial sources live outside this checkout; skip rather than
            # report a false failure. Mock MP4 never needs them.
            self.skipTest('spatial converter sources are not present in this checkout')
        payload = base64.b64decode(cli_worker.archive_source(repo))
        with tarfile.open(fileobj=io.BytesIO(payload), mode='r:gz') as archive:
            names = archive.getnames()
        self.assertIn('swift/converter/spatial_converter/checkpoints.py', names)
        self.assertIn('backend/processing/normalize_video.py', names)
        self.assertTrue(all(not name.startswith('/') and '..' not in Path(name).parts for name in names))
        self.assertFalse(any(name.endswith(('.mp4', '.pth')) or 'token' in name for name in names))

    def test_remote_plain_http_rejected_before_claim(self):
        with tempfile.TemporaryDirectory() as tmp:
            token = Path(tmp) / 'secret'
            token.write_text('fixture')
            args = argparse.Namespace(token_file=token, backend='http://example.test')
            with patch('cli_worker.requests.Session') as session:
                with self.assertRaisesRegex(ValueError, 'HTTPS'):
                    cli_worker.run_one(args)
                session.assert_not_called()

    def test_idle_claim_does_not_invoke_gpu(self):
        with tempfile.TemporaryDirectory() as tmp:
            token = Path(tmp) / 'secret'
            token.write_text('fixture')
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001', method='vda-small')
            response = Mock(status_code=204)
            client = MagicMock(headers={})
            client.__enter__.return_value = client
            client.request.return_value = response
            with patch('cli_worker.requests.Session', return_value=client), patch('cli_worker.archive_source', return_value=''), patch('cli_worker.remote_execute') as remote:
                self.assertEqual(cli_worker.run_one(args), {'status': 'idle'})
                remote.assert_not_called()
            self.assertEqual(client.request.call_args.kwargs['json']['pipelines'], ['vda-depth-v1'])

    def test_unchanged_progress_still_sends_heartbeat(self):
        """A silent worker loses its lease, so repeated heartbeats must hit the network."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token = root / 'secret'
            token.write_text('fixture')
            source = root / 'input.mp4'
            source.write_bytes(b'fixture')
            digest = cli_worker.hashlib.sha256(b'fixture').hexdigest()
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                method='vda-small', seconds=1, long_edge=480, gpu='T4', repo=Path(__file__).resolve().parents[2],
                session='fixture', heartbeat_seconds=0.01, evidence=root / 'evidence')

            claim = Mock(status_code=200)
            claim.json.return_value = dict(job_id='job-1', lease_token='lease',
                lease_expires_at=(datetime.now(timezone.utc) + timedelta(seconds=900)).isoformat(),
                source=dict(url='http://127.0.0.1:8001/source', size=7, sha256=digest))
            download = Mock(status_code=200, content=b'fixture')
            heartbeat = Mock(status_code=200)
            heartbeat_calls = []

            def request(method, url, **kwargs):
                if url.endswith('/claim'):
                    return claim
                if url.endswith('/source'):
                    return download
                if url.endswith('/heartbeat'):
                    heartbeat_calls.append(kwargs['json'])
                    return heartbeat
                return Mock(status_code=202, json=lambda: {})

            client = MagicMock(headers={})
            client.__enter__.return_value = client
            client.request.side_effect = request
            client.post.side_effect = lambda url, **kwargs: request('POST', url, **kwargs)
            released = threading.Event()

            def fake_execute(session, script, directory, label, timeout=2100):
                # Hold the job open with no progress change, as a long inference would.
                released.wait(1)
                released.wait(1)
                return 'NOWAY_RESULT:' + cli_worker.json.dumps(dict(status='failed'))

            with patch('cli_worker.requests.Session', return_value=client), \
                    patch('cli_worker.archive_source', return_value=''), patch('cli_worker.remote_execute', side_effect=fake_execute):
                with self.assertRaisesRegex(RuntimeError, 'Guest pipeline failed'):
                    cli_worker.run_one(args)

            progress_values = [call['progress'] for call in heartbeat_calls]
            self.assertGreaterEqual(len(progress_values), 2)
            self.assertEqual(progress_values[0], progress_values[1])

    def test_rejected_heartbeat_prevents_result_publication(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token = root / 'secret'
            token.write_text('fixture')
            digest = cli_worker.hashlib.sha256(b'fixture').hexdigest()
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                method='vda-small', seconds=1, long_edge=480, gpu='T4', repo=Path(__file__).resolve().parents[2],
                session='fixture', heartbeat_seconds=0.01, evidence=root / 'evidence')
            claim = Mock(status_code=200)
            claim.json.return_value = dict(job_id='job-2', lease_token='lease',
                lease_expires_at=(datetime.now(timezone.utc) + timedelta(seconds=900)).isoformat(),
                source=dict(url='http://127.0.0.1:8001/source', size=7, sha256=digest))
            posted = []

            def request(method, url, **kwargs):
                if url.endswith('/claim'):
                    return claim
                if url.endswith('/source'):
                    return Mock(status_code=200, content=b'fixture')
                if url.endswith('/heartbeat'):
                    return Mock(status_code=409)
                posted.append(url)
                return Mock(status_code=202, json=lambda: {})

            client = MagicMock(headers={})
            client.__enter__.return_value = client
            client.request.side_effect = request
            client.post.side_effect = lambda url, **kwargs: request('POST', url, **kwargs)
            bundle = root / 'bundle.zip'
            bundle.write_bytes(b'zip')

            def fake_execute(session, script, directory, label, timeout=2100):
                if label == 'run':
                    threading.Event().wait(0.3)
                    return 'NOWAY_RESULT:' + cli_worker.json.dumps(
                        dict(status='complete', remote_job=str(root), bundle_bytes=3))
                (directory / 'bundle.zip').write_bytes(b'zip')
                return 'NOWAY_BUNDLE:' + base64.b64encode(b'zip').decode()

            with patch('cli_worker.requests.Session', return_value=client), \
                    patch('cli_worker.archive_source', return_value=''), patch('cli_worker.remote_execute', side_effect=fake_execute):
                with self.assertRaisesRegex(RuntimeError, 'Lease lost'):
                    cli_worker.run_one(args)
            # A lost lease must not publish a result or fight the 409 with /fail.
            self.assertFalse(any(url.endswith('/result') for url in posted))
            self.assertFalse(any(call.args[1].endswith('/fail') for call in client.request.call_args_list))

    def test_mock_mp4_claims_exact_job_and_publishes_bundle(self):
        """Mock remote: the selected job is claimed by id and its bundle is uploaded."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token = root / 'secret'
            token.write_text('fixture')
            digest = cli_worker.hashlib.sha256(b'fixture').hexdigest()
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                method='vda-small', seconds=1, long_edge=480, gpu='T4',
                repo=Path(__file__).resolve().parents[2], session='fixture',
                heartbeat_seconds=0.01, evidence=root / 'evidence', mock_mp4=True,
                expected_job_id='job-3')
            claim = Mock(status_code=200)
            claim.json.return_value = dict(job_id='job-3', lease_token='lease',
                lease_expires_at=(datetime.now(timezone.utc) + timedelta(seconds=900)).isoformat(),
                source=dict(url='http://127.0.0.1:8001/source', size=7, sha256=digest))
            claim_bodies, result_calls = [], []

            def request(method, url, **kwargs):
                if url.endswith('/claim'):
                    claim_bodies.append(kwargs['json'])
                    return claim
                if url.endswith('/source'):
                    return Mock(status_code=200, content=b'fixture')
                if url.endswith('/heartbeat'):
                    return Mock(status_code=200)
                if url.endswith('/result'):
                    result_calls.append(kwargs)
                    return Mock(status_code=200, json=lambda: dict(status='ready'))
                raise AssertionError(url)

            client = MagicMock(headers={})
            client.request.side_effect = request
            client.post.side_effect = lambda url, **kwargs: request('POST', url, **kwargs)
            client.__enter__.return_value = client
            bundle = b'PK fixture'

            def fake_execute(args_, script, directory, label, timeout=2100):
                if label == 'run':
                    return 'NOWAY_RESULT:' + cli_worker.json.dumps(
                        dict(status='complete', remote_job=str(root), bundle_bytes=len(bundle)))
                return 'NOWAY_BUNDLE:' + base64.b64encode(bundle).decode()

            with patch('cli_worker.requests.Session', return_value=client), \
                    patch('cli_worker.execute_remote', side_effect=fake_execute):
                result = cli_worker.run_one(args)

            self.assertEqual(result, dict(status='ready'))
            self.assertEqual(claim_bodies[0]['job_id'], 'job-3')
            self.assertEqual(claim_bodies[0]['formats'], ['mp4-v1'])
            self.assertEqual(claim_bodies[0]['pipelines'], ['mp4-passthrough-v1'])
            self.assertEqual(len(result_calls), 1)
            self.assertEqual(result_calls[0]['data']['lease_token'], 'lease')

    def test_official_proxy_executor_receives_guest_and_keeps_secrets_out(self):
        """Mock the runtime proxy: the guest runs there, and only redacted data is saved."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token = root / 'secret'
            token.write_text('fixture')
            digest = cli_worker.hashlib.sha256(b'fixture').hexdigest()
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                method='vda-small', seconds=None, long_edge=480, gpu='T4', repo=root,
                session=None, heartbeat_seconds=0.01, evidence=root / 'evidence', mock_mp4=True,
                passthrough=True, expected_job_id='job-4', request_id='request-4',
                account='fixture@example.test', colab_src=None)
            claim = Mock(status_code=200)
            claim.json.return_value = dict(job_id='job-4', lease_token='lease',
                lease_expires_at=(datetime.now(timezone.utc) + timedelta(seconds=900)).isoformat(),
                source=dict(url='http://127.0.0.1:8001/source', size=7, sha256=digest))

            def request(method, url, **kwargs):
                if url.endswith('/claim'):
                    return claim
                if url.endswith('/source'):
                    return Mock(status_code=200, content=b'fixture')
                if url.endswith('/heartbeat'):
                    return Mock(status_code=200)
                return Mock(status_code=200, json=lambda: dict(status='ready'))

            client = MagicMock(headers={})
            client.request.side_effect = request
            client.post.side_effect = lambda url, **kwargs: request('POST', url, **kwargs)
            client.__enter__.return_value = client
            scripts = []
            staged_file = root / 'staged.mp4'

            def fake_official(args_, script, directory, label):
                scripts.append((label, script))
                if label.startswith('stage-'):
                    if 'write_bytes' in script:
                        staged_file.write_bytes(b'')
                    elif 'NOWAY_SHA' in script:
                        import hashlib
                        return 'NOWAY_SHA:' + hashlib.sha256(staged_file.read_bytes()).hexdigest()
                    else:
                        chunk = ast.literal_eval(script.split('base64.b64decode(')[1].split(')')[0])
                        with staged_file.open('ab') as stream:
                            stream.write(base64.b64decode(chunk))
                    return 'NOWAY_STAGED'
                (directory / (label + '-runtime.json')).write_text('{"status": "official_runtime_bound"}')
                if label == 'run':
                    return 'NOWAY_RESULT:' + cli_worker.json.dumps(
                        dict(status='complete', remote_job=str(root), bundle_bytes=3))
                return 'NOWAY_BUNDLE:' + base64.b64encode(b'zip').decode()

            with patch('cli_worker.requests.Session', return_value=client), \
                    patch('cli_worker.official_runtime_execute', side_effect=fake_official):
                result = cli_worker.run_one(args)

            self.assertEqual(result, dict(status='ready'))
            run_script = dict(scripts)['run']
            self.assertIn('Mock MP4 guest', run_script)  # the mock guest is inlined
            self.assertNotIn('vda-depth', run_script)
            self.assertIn("'upload_path'", run_script)
            self.assertIn("'passthrough': True", run_script)
            saved = ' '.join(p.read_text() for p in (root / 'evidence').rglob('*') if p.is_file())
            self.assertNotIn('lease', saved)
            self.assertNotIn('fixture@example.test', saved)


    def test_idle_claim_allocates_nothing(self):
        """204 means no runtime is requested at all."""
        with tempfile.TemporaryDirectory() as tmp:
            token = Path(tmp) / 'secret'
            token.write_text('fixture')
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                                      method='vda-small', mock_mp4=True, expected_job_id='job-9')
            allocation = Mock(side_effect=AssertionError('must not allocate on 204'))
            args.allocation, args.provider, args.keep_runtime = allocation, Mock(), False
            client = MagicMock(headers={})
            client.request.return_value = Mock(status_code=204)
            with patch('cli_worker.requests.Session', return_value=client):
                self.assertEqual(cli_worker.run_one(args), {'status': 'idle'})
            allocation.assert_not_called()

    def test_allocation_happens_only_after_successful_claim(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token = root / 'secret'
            token.write_text('fixture')
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                                      method='vda-small', mock_mp4=True, expected_job_id='job-10',
                                      evidence=root / 'evidence', provider=Mock(), keep_runtime=False,
                                      heartbeat_seconds=0.01, passthrough=True, gpu='T4',
                                      seconds=None, long_edge=480)
            order = []
            claim = Mock(status_code=200)
            claim.json.return_value = dict(job_id='job-10', lease_token='lease',
                lease_expires_at=(datetime.now(timezone.utc) + timedelta(seconds=900)).isoformat(),
                source=dict(url='http://127.0.0.1:8001/source', size=len(CLIP_BYTES),
                            sha256=cli_worker.hashlib.sha256(CLIP_BYTES).hexdigest()))
            client = MagicMock(headers={})
            client.request.side_effect = lambda *a, **k: ((order.append('claim'), claim)[1] if a[1].endswith('/claim')
                        else Mock(status_code=200, content=CLIP_BYTES))
            client.__enter__.return_value = client

            def allocation():
                order.append('allocate')
                return 'target', dict(request_id='r-10')

            # The runtime is already allocated, so the clip is staged before the guest.
            args.request_id = 'r-10'
            args.colab_src = '/noway'
            args.allocation = allocation
            # Keep the real process_lease so allocation happens where the
            # heartbeat is already running; stop at the remote execution.
            with patch('cli_worker.requests.Session', return_value=client), \
                    patch('cli_worker.stage_upload', return_value='/content/staged.mp4'), \
                    patch('cli_worker.execute_remote', side_effect=lambda *a, **k: (order.append('process'), (_ for _ in ()).throw(RuntimeError('stop')))[1]):
                with self.assertRaisesRegex(RuntimeError, 'stop'):
                    cli_worker.run_one(args)
            self.assertEqual(order, ['claim', 'allocate', 'process'])

    def test_heartbeat_fires_while_allocation_blocks(self):
        """Allocation runs after the heartbeat starts, so the lease stays alive."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token = root / 'secret'
            token.write_text('fixture')
            payload = b'fixture'
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                                      method='vda-small', mock_mp4=True, expected_job_id='job-11',
                                      evidence=root / 'evidence', provider=Mock(), keep_runtime=False,
                                      heartbeat_seconds=0.01, passthrough=True, gpu='T4',
                                      seconds=None, long_edge=480, account='a@example.test')
            heartbeats, allocation_time = [], threading.Event()

            def request(method, url, **kwargs):
                if url.endswith('/claim'):
                    lease = Mock(status_code=200)
                    lease.json.return_value = dict(job_id='job-11', lease_token='lease',
                        lease_expires_at=(datetime.now(timezone.utc) + timedelta(seconds=900)).isoformat(),
                        source=dict(url='http://127.0.0.1:8001/source', size=len(payload),
                                    sha256=cli_worker.hashlib.sha256(payload).hexdigest()))
                    return lease
                if url.endswith('/source'):
                    return Mock(status_code=200, content=payload)
                if url.endswith('/heartbeat'):
                    heartbeats.append(kwargs['json']['progress'])
                    return Mock(status_code=200)
                return Mock(status_code=200)

            client = MagicMock(headers={})
            client.request.side_effect = request
            client.post.side_effect = lambda url, **kwargs: request('POST', url, **kwargs)
            client.__enter__.return_value = client

            def allocation():
                allocation_time.set()
                time.sleep(0.15)  # slow allocation
                return 'target', dict(request_id='r-11')

            args.allocation = allocation
            with patch('cli_worker.requests.Session', return_value=client), \
                    patch('cli_worker.execute_remote', side_effect=RuntimeError('stop after allocation')):
                with self.assertRaisesRegex(RuntimeError, 'stop after allocation'):
                    cli_worker.run_one(args)
            self.assertTrue(allocation_time.is_set())
            self.assertTrue(heartbeats, 'heartbeat must fire while allocation blocks')
            self.assertEqual(client.request.call_args_list[-1].args[1].rsplit('/', 1)[-1], 'fail')

    def test_foreign_origin_source_is_rejected_before_network(self):
        """A malicious lease URL never receives the worker token."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token = root / 'secret'
            token.write_text('fixture')
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                                      method='vda-small', mock_mp4=True, expected_job_id='job-12',
                                      evidence=root / 'evidence', heartbeat_seconds=0.01,
                                      passthrough=True, gpu='T4', seconds=None, long_edge=480)
            lease = Mock(status_code=200)
            lease.json.return_value = dict(job_id='job-12', lease_token='lease',
                lease_expires_at=(datetime.now(timezone.utc) + timedelta(seconds=900)).isoformat(),
                source=dict(url='http://evil.example/source', size=7, sha256='0' * 64))
            calls = []
            client = MagicMock(headers={})
            def request(method, url, **kwargs):
                calls.append(url)
                if url.endswith('/claim'):
                    return lease
                return Mock(status_code=200)
            client.request.side_effect = request
            client.post.side_effect = lambda url, **kwargs: request('POST', url, **kwargs)
            client.__enter__.return_value = client
            with patch('cli_worker.requests.Session', return_value=client):
                with self.assertRaisesRegex(ValueError, 'same origin'):
                    cli_worker.run_one(args)
            self.assertFalse(any('evil.example' in url for url in calls))


if __name__ == '__main__':
    unittest.main()
    def test_stage_upload_chunks_and_verifies_hash(self):
        """A large clip is written in pieces and only accepted if the hash matches."""
        payload = b'x' * 25
        fingerprint = cli_worker.hashlib.sha256(payload).hexdigest()
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            args = argparse.Namespace(request_id='request-5')
            remote = {}
            scripts = []

            def fake_execute(args_, script, directory_, label):
                scripts.append((label, script))
                if 'NOWAY_SHA:' in script:
                    return 'NOWAY_SHA:' + fingerprint
                if 'write_bytes' in script:
                    remote['data'] = b''
                else:
                    chunk = script.split('base64.b64decode(')[1].split(')')[0]
                    remote['data'] += base64.b64decode(ast.literal_eval(chunk))
                return 'NOWAY_STAGED'

            with patch('cli_worker.execute_remote', side_effect=fake_execute):
                path = cli_worker.stage_upload(args, payload, fingerprint, directory, chunk_bytes=10)
            self.assertIn(fingerprint[:12], path)
            self.assertEqual(remote['data'], payload)
            self.assertEqual([label for label, _ in scripts][0], 'stage-0')
            self.assertEqual(len([s for s in scripts if s[0].startswith('stage-')]), 5)

    def test_stage_upload_rejects_hash_mismatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            args = argparse.Namespace(request_id='request-6')
            with patch('cli_worker.execute_remote', side_effect=lambda *a: 'NOWAY_SHA:' + '0' * 64):
                with self.assertRaisesRegex(ValueError, 'Staged upload hash mismatch'):
                    cli_worker.stage_upload(args, b'abc', 'a' * 64, Path(tmp))


