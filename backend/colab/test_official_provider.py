"""Provider result capture and cleanup after a confirmed allocation."""
import argparse
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch

import cli_worker
import official_provider
import runtime_pool


class FakePublic:
    """Stands in for colab.commands.public_runtime.new_official."""

    def __init__(self, payload, exit_code=None):
        self.payload, self.exit_code = payload, exit_code

    def new_official(self, **kwargs):
        print(self.payload)
        if self.exit_code is not None:
            raise CLIExit(self.exit_code)


class CLIExit(RuntimeError):
    """Same contract as click/typer Exit: an Exception carrying exit_code."""

    def __init__(self, exit_code):
        super().__init__(exit_code)
        self.exit_code = exit_code


class ProviderTests(unittest.TestCase):
    def test_confirmed_plus_nonzero_exit_is_captured(self):
        payload = '{"account": "a@example.test", "gpu": "T4", "status": "confirmed", "runtime": "runtimes/dot-x", "request_id": "r-1"}'
        provider = official_provider.OfficialProvider('a@example.test')
        with patch.object(provider, '_modules', return_value=(None, FakePublic(payload, exit_code=1))):
            result = provider.create('r-1', 'T4', 'STANDARD')
        self.assertEqual(result['status'], 'confirmed')
        self.assertEqual(result['runtime'], 'runtimes/dot-x')
        self.assertEqual(result['exit_status'], 1)

    def test_exit_without_json_is_unknown(self):
        provider = official_provider.OfficialProvider('a@example.test')
        with patch.object(provider, '_modules', return_value=(None, FakePublic('not json', exit_code=3))):
            result = provider.create('r-1', 'T4', 'STANDARD')
        self.assertEqual(result['status'], 'unknown')
        self.assertIn('exit 3', result['reason'])


class CleanupTests(unittest.TestCase):
    def test_exception_after_confirm_still_releases(self):
        """allocation() raises, but a confirmed runtime is adopted and released."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            token = root / 'secret'
            token.write_text('fixture')
            store = runtime_pool.RequestStore(root / 'requests')
            store.save('job-1', dict(job_id='job-1', request_id='r-1', gpu='T4',
                                     shape='STANDARD', status='issued', issued=True))
            provider = MagicMock()
            provider.status.return_value = dict(status='confirmed', runtime='runtimes/dot-x')
            provider.attach.return_value = 'target'
            args = argparse.Namespace(token_file=token, backend='http://127.0.0.1:8001',
                                      provider=provider, request_store=store, keep_runtime=False,
                                      allocation=MagicMock(side_effect=AttributeError('boom')))
            client = MagicMock()
            lease = dict(job_id='job-1', lease_token='lease',
                         lease_expires_at='2099-01-01T00:00:00+00:00',
                         source=dict(url='http://127.0.0.1:8001/source', size=1, sha256='0' * 64))
            with patch.object(cli_worker, 'claim_one', return_value=(client, lease)):
                with self.assertRaises(AttributeError):
                    cli_worker.run_one(args)
            provider.attach.assert_called_once_with('r-1', 'T4', 'STANDARD')
            provider.release.assert_called_once_with('target')


class ReadinessTests(unittest.TestCase):
    def test_issued_unconfirmed_request_is_not_ready(self):
        """A claim now would only reconcile, so the job must not be burned."""
        with tempfile.TemporaryDirectory() as tmp:
            store = runtime_pool.RequestStore(Path(tmp))
            store.save('job-1', dict(job_id='job-1', request_id='r-1', gpu='T4',
                                     shape='STANDARD', status='issued', issued=True))
            provider = MagicMock(status=MagicMock(return_value=dict(status='absent')))
            ok, reason = cli_worker.allocation_readiness(provider, 'job-1', store)
            self.assertFalse(ok)
            self.assertIn('r-1', reason)
            provider.create.assert_not_called()

    def test_fresh_or_confirmed_request_is_ready(self):
        with tempfile.TemporaryDirectory() as tmp:
            store = runtime_pool.RequestStore(Path(tmp))
            provider = MagicMock()
            self.assertEqual(cli_worker.allocation_readiness(provider, 'job-2', store), (True, 'ready'))
            store.save('job-3', dict(job_id='job-3', request_id='r-3', gpu='T4',
                                     shape='STANDARD', status='confirmed', issued=True))
            provider.status.return_value = dict(status='confirmed')
            self.assertEqual(cli_worker.allocation_readiness(provider, 'job-3', store), (True, 'ready'))


if __name__ == '__main__':
    unittest.main()
