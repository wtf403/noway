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
        with runtime_pool.JobLock(self.locks, job):
            return runtime_pool.acquire_runtime(job, self.store, provider)

    def test_first_acquire_marks_issued_before_post(self):
        seen = []

        class Inspecting(FakeProvider):
            def create(self, request_id, gpu, shape):
                seen.append(self.record_status())
                return super().create(request_id, gpu, shape)

        provider = Inspecting()
        provider.record_status = lambda: self.store.load('job-1')['status']
        self.acquire(provider)
        self.assertEqual(seen, ['issued'])  # persisted before the POST
        self.assertEqual(self.store.load('job-1')['status'], 'confirmed')

    def test_crash_after_post_then_absent_never_reallocates(self):
        record = dict(job_id='job-1', request_id='r-1', gpu='T4', shape='STANDARD',
                      status='unknown', issued=True)
        self.store.save('job-1', record)
        provider = FakeProvider(statuses=[dict(status='absent')])
        with self.assertRaisesRegex(runtime_pool.AllocationError, 'refusing to allocate again'):
            self.acquire(provider)
        self.assertEqual(provider.created, [])
        self.assertEqual(self.store.load('job-1')['request_id'], 'r-1')

    def test_lost_reply_is_reconciled_not_reposted(self):
        class LostReply(FakeProvider):
            def create(self, request_id, gpu, shape):
                self.created.append(request_id)
                raise TimeoutError('lost reply')

        provider = LostReply()
        with self.assertRaises(TimeoutError):
            self.acquire(provider)
        provider.statuses = [dict(status='absent')]
        with self.assertRaisesRegex(runtime_pool.AllocationError, 'refusing'):
            self.acquire(provider)
        self.assertEqual(len(provider.created), 1)

    def test_reconcile_confirms_without_post(self):
        self.store.save('job-1', dict(job_id='job-1', request_id='r-1', gpu='T4', shape='STANDARD',
                                      status='unknown', issued=True))
        provider = FakeProvider(statuses=[dict(status='confirmed', runtime='runtimes/x')])
        target, record = self.acquire(provider)
        self.assertEqual(target, 'target-r-1')
        self.assertEqual(provider.created, [])
        self.assertEqual(record['status'], 'confirmed')

    def test_operator_reset_allows_new_record_only_when_terminal(self):
        self.store.save('job-1', dict(job_id='job-1', request_id='r-1', gpu='T4', shape='STANDARD',
                                      status='unknown', issued=True))
        provider = FakeProvider(statuses=[dict(status='absent')])
        with self.assertRaisesRegex(runtime_pool.AllocationError, 'operator'):
            runtime_pool.reset_request(self.store, 'job-1', provider)
        runtime_pool.reset_request(self.store, 'job-1', provider, operator_confirmed_terminal=True)
        self.assertIsNone(self.store.load('job-1'))

    def test_reset_refused_while_runtime_still_confirmed(self):
        self.store.save('job-1', dict(job_id='job-1', request_id='r-1', gpu='T4', shape='STANDARD',
                                      status='confirmed', issued=True))
        provider = FakeProvider(statuses=[dict(status='confirmed')])
        with self.assertRaisesRegex(runtime_pool.AllocationError, 'release it'):
            runtime_pool.reset_request(self.store, 'job-1', provider, operator_confirmed_terminal=True)

    def test_flock_is_held_for_the_whole_lifecycle(self):
        provider = FakeProvider()
        with runtime_pool.JobLock(self.locks, 'job-1'):
            target, _ = runtime_pool.acquire_runtime('job-1', self.store, provider)
            with self.assertRaisesRegex(runtime_pool.AllocationError, 'already being processed'):
                with runtime_pool.JobLock(self.locks, 'job-1'):
                    pass
            provider.release(target)
        # After release the lock can be taken again; no stale file blocks it.
        with runtime_pool.JobLock(self.locks, 'job-1'):
            pass

    def test_blocked_result_is_reported(self):
        provider = FakeProvider(results=[dict(status='blocked', reason='no capacity')])
        with self.assertRaisesRegex(runtime_pool.AllocationBlocked, 'no capacity'):
            self.acquire(provider)
        self.assertEqual(self.store.load('job-1')['status'], 'blocked')


class ReleaseLifecycleTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.store = runtime_pool.RequestStore(Path(self.tmp.name))

    def tearDown(self):
        self.tmp.cleanup()

    def test_verified_release_is_terminal_and_allows_one_fresh_request(self):
        self.store.save('job-1', dict(job_id='job-1', request_id='r-old', gpu='T4',
                                     shape='STANDARD', status='confirmed', issued=True))
        provider = FakeProvider(statuses=[dict(status='absent')])
        self.assertEqual(runtime_pool.mark_released(self.store, 'job-1', provider, 'r-old'), 'terminal')
        record = self.store.load('job-1')
        self.assertEqual((record['status'], record['issued']), ('released', False))
        self.assertNotEqual(record['request_id'], 'r-old')
        # A retry may allocate exactly one fresh request.
        provider = FakeProvider()
        runtime_pool.acquire_runtime('job-1', self.store, provider)
        self.assertEqual(len(provider.created), 1)
        self.assertEqual(provider.created[0], record['request_id'])

    def test_failed_release_does_not_reset(self):
        self.store.save('job-1', dict(job_id='job-1', request_id='r-old', gpu='T4',
                                     shape='STANDARD', status='confirmed', issued=True))
        for status, expected in ((dict(status='confirmed'), 'still-confirmed'),
                                 (dict(status='unknown'), 'uncertain:unknown')):
            provider = FakeProvider(statuses=[status])
            self.assertEqual(runtime_pool.mark_released(self.store, 'job-1', provider, 'r-old'), expected)
            record = self.store.load('job-1')
            self.assertEqual((record['request_id'], record['issued']), ('r-old', True))


if __name__ == '__main__':
    unittest.main()
