"""CPU-only guest tests. They prove bundle shape and admission, not T4 execution."""
import base64
import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import remote_mock_mp4 as guest

CLIP = Path(__file__).resolve().parents[2] / 'outputs/video-orchestration/normalized-smoke/source.mp4'


class MockMP4GuestTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.payload = CLIP.read_bytes()

    def tearDown(self):
        self.tmp.cleanup()

    def config(self, **extra):
        return dict(job_id='guest-test', root=str(self.root), input=base64.b64encode(self.payload).decode(),
                    upload_sha256=hashlib.sha256(self.payload).hexdigest(), passthrough=True, **extra)

    def test_passthrough_is_source_only_zip_with_exact_hash(self):
        with patch.object(guest, 'gpu_identity', return_value=dict(accelerator='Tesla T4', cuda_available=True)):
            receipt = guest.execute(self.config(expected_gpu='T4'))
        self.assertEqual(receipt['status'], 'complete')
        self.assertEqual(receipt['manifest']['mock_operation'], 'exact-copy-passthrough')
        self.assertEqual(receipt['manifest']['source_sha256'], hashlib.sha256(self.payload).hexdigest())
        with zipfile.ZipFile(Path(receipt['remote_job']) / 'bundle.zip') as archive:
            self.assertEqual(archive.namelist(), ['source.mp4'])
            self.assertEqual(archive.read('source.mp4'), self.payload)

    def test_wrong_gpu_is_rejected(self):
        for actual in ('Tesla L4', 'cpu'):
            with patch.object(guest, 'gpu_identity', return_value=dict(accelerator=actual, cuda_available=actual != 'cpu')):
                with self.assertRaisesRegex(RuntimeError, 'Requested T4'):
                    guest.execute(self.config(expected_gpu='T4'))

    def test_retry_uses_new_attempt_directory(self):
        with patch.object(guest, 'gpu_identity', return_value=dict(accelerator='Tesla T4', cuda_available=True)):
            first = guest.execute(self.config())
            second = guest.execute(self.config())
        self.assertTrue(first['remote_job'].endswith('attempt-1'))
        self.assertTrue(second['remote_job'].endswith('attempt-2'))
        self.assertTrue(Path(first['remote_job'], 'bundle.zip').is_file())


if __name__ == '__main__':
    unittest.main()
