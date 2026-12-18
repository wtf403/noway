"""CPU-only control-flow tests; these never prove GPU inference."""
import json
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

import worker


class WorkerTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / 'input.mp4').write_bytes(b'fixture, not a real video')
        (self.root / 'video_depth_anything_vits.pth').write_bytes(b'fixture, not weights')
        self.job = dict(schema_version=1, job_id='cpu-negative', pipeline='vda-depth-v1',
            input_path=str(self.root / 'input.mp4'), output_dir=str(self.root / 'outputs'),
            checkpoint_sha256=worker.digest(self.root / 'video_depth_anything_vits.pth'))

    def tearDown(self):
        self.tmp.cleanup()

    def run_job(self):
        return worker.run(self.job, self.root, self.root, self.root, self.root / 'work')

    def test_cpu_cannot_publish_ready(self):
        fake = types.SimpleNamespace(cuda=types.SimpleNamespace(is_available=lambda: False))
        with patch.dict(sys.modules, torch=fake):
            result = self.run_job()
        self.assertEqual(result['status'], 'failed')
        self.assertIn('CUDA GPU required', result['error'])
        target = self.root / 'outputs/cpu-negative'
        self.assertEqual(json.loads((target / 'result.json').read_text())['status'], 'failed')
        self.assertFalse((target / 'manifest.json').exists())
        self.assertEqual(len(list(target.parent.iterdir())), 1)

    def test_mismatched_hash_rejected(self):
        self.job['checkpoint_sha256'] = '0' * 64
        with self.assertRaisesRegex(ValueError, 'SHA256 mismatch'):
            self.run_job()

    def test_unsafe_id_rejected(self):
        self.job['job_id'] = '../escape'
        with self.assertRaisesRegex(ValueError, 'Unsafe job_id'):
            self.run_job()

    def test_existing_result_preserved(self):
        path = self.root / 'outputs/cpu-negative'
        path.mkdir(parents=True)
        (path / 'marker').write_text('keep')
        with self.assertRaises(FileExistsError):
            self.run_job()
        self.assertEqual((path / 'marker').read_text(), 'keep')

    def test_unbounded_timeout_rejected(self):
        self.job['timeout_seconds'] = 99999
        with self.assertRaisesRegex(ValueError, 'timeout_seconds'):
            self.run_job()

    def test_notebook_cells_parse(self):
        notebook = json.loads(Path(__file__).with_name('noway-depth.ipynb').read_text())
        for cell in notebook['cells']:
            if cell['cell_type'] == 'code':
                compile(''.join(cell['source']), '<notebook>', 'exec')
        self.assertTrue(all(not cell.get('outputs') for cell in notebook['cells']))


if __name__ == '__main__':
    unittest.main()
