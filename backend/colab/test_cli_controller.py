"""CPU protocol checks; independent of live CUDA E2E evidence."""
import argparse
import base64
import io
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import Mock, patch

import cli_worker


class ControllerTests(unittest.TestCase):
    def test_archive_has_complete_minimal_converter(self):
        repo = Path(__file__).resolve().parents[2]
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
            client = Mock(headers={})
            client.request.return_value = response
            with patch('cli_worker.requests.Session', return_value=client), patch('cli_worker.remote_execute') as remote:
                self.assertEqual(cli_worker.run_one(args), {'status': 'idle'})
                remote.assert_not_called()
            self.assertEqual(client.request.call_args.kwargs['json']['pipelines'], ['vda-depth-v1'])


if __name__ == '__main__':
    unittest.main()
