"""Allocation lifecycle with a fake provider. Never allocates a real runtime."""
from pathlib import Path
import tempfile
import unittest

import runtime_pool


class FakeProvider:
    def __init__(self, statuses=(), results=()):
        self.statuses = list(statuses)
        self.results = list(results)
        self.created = []
        self.released = []

    def status(self, request_id, gpu, shape):
        return self.statuses.pop(0) if self.statuses else dict(status='absent')

    def create(self, request_id, gpu, shape):
        self.created.append(request_id)
        return self.results.pop(0) if self.results else dict(status='confirmed', runtime='runtimes/x')

    def attach(self, request_id, gpu, shape):
        return 'target-' + request_id

    def release(self, target):
        self.released.append(target)


class RuntimePoolTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.store = runtime_pool.RequestStore(self.root / 'requests')
        self.locks = self.root / 'locks'

    def tearDown(self):
        self.tmp.cleanup()

    def acquire(self, provider, job='job-1'):
        return runtime_pool.acquire_runtime(job, self.store, self.locks, provider)

    def test_one_request_id_is_persisted_and_reused(self):
        provider = FakeProvider()
        _, first = self.acquire(provider)
        _, second = self.acquire(provider)
        self.assertEqual(first['request_id'], second['request_id'])
        self.assertEqual(len(provider.created), 1)  # second run reconciled, no POST
        self.assertEqual(self.store.load('job-1')['status'], 'confirmed')

    def test_ambiguous_create_is_not_retried(self):
        provider = FakeProvider(results=[dict(status='unknown')])
        with self.assertRaisesRegex(runtime_pool.AllocationError, 'unknown'):
            self.acquire(provider)
        self.assertEqual(self.store.load('job-1')['status'], 'unknown')
        # Next run reconciles: provider says pending -> refuse, still no POST.
        provider.statuses = [dict(status='pending')]
        with self.assertRaisesRegex(runtime_pool.AllocationError, 'reconcile'):
            self.acquire(provider)
        self.assertEqual(len(provider.created), 1)

    def test_reconcile_confirms_before_allocating(self):
        self.store.save('job-1', dict(job_id='job-1', request_id='r-1', gpu='T4', shape='STANDARD', status='unknown'))
        provider = FakeProvider(statuses=[dict(status='confirmed', runtime='runtimes/x')])
        target, record = self.acquire(provider)
        self.assertEqual(target, 'target-r-1')
        self.assertEqual(provider.created, [])
        self.assertEqual(record['status'], 'confirmed')

    def test_second_worker_is_locked_out(self):
        lock_directory = self.locks
        with runtime_pool.JobLock(lock_directory, 'job-1'):
            with self.assertRaisesRegex(runtime_pool.AllocationError, 'already being processed'):
                self.acquire(FakeProvider())

    def test_release_is_recorded(self):
        provider = FakeProvider()
        target, _ = self.acquire(provider)
        provider.release(target)
        self.assertEqual(provider.released, [target])

    def test_blocked_result_is_reported(self):
        provider = FakeProvider(results=[dict(status='blocked', reason='no capacity')])
        with self.assertRaisesRegex(runtime_pool.AllocationError, 'no capacity'):
            self.acquire(provider)
        self.assertEqual(self.store.load('job-1')['status'], 'blocked')


if __name__ == '__main__':
    unittest.main()
