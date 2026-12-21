"""Server-side Colab runtime allocation for one worker job.

Design rules:
- one persisted request id per job, reused after a crash (never a second POST);
- single-flight per job via an exclusive lock file;
- an ambiguous allocate response is reconciled against the saved receipt
  before any retry;
- at most one runtime per job, released on exit unless explicitly kept.
The provider is injected so lifecycle tests need no GPU.
"""
import json
import os
from pathlib import Path
import time
import uuid


class AllocationError(RuntimeError):
    pass


class RequestStore:
    """Persist the request id and receipt for one job, atomically."""

    def __init__(self, directory):
        self.directory = Path(directory)

    def path(self, job_id):
        return self.directory / f'{job_id}.json'

    def load(self, job_id):
        try:
            return json.loads(self.path(job_id).read_text())
        except FileNotFoundError:
            return None

    def save(self, job_id, record):
        self.directory.mkdir(parents=True, exist_ok=True)
        temporary = self.path(job_id).with_suffix('.tmp')
        temporary.write_text(json.dumps(record, indent=2))
        os.replace(temporary, self.path(job_id))


class JobLock:
    """Exclusive, non-blocking per-job lock; a second worker exits immediately."""

    def __init__(self, directory, job_id):
        self.directory, self.job_id = Path(directory), job_id

    def __enter__(self):
        self.directory.mkdir(parents=True, exist_ok=True)
        self.path = self.directory / f'{self.job_id}.lock'
        try:
            descriptor = os.open(self.path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        except FileExistsError:
            raise AllocationError(f'job {self.job_id} is already being processed') from None
        os.write(descriptor, str(os.getpid()).encode())
        os.close(descriptor)
        return self

    def __exit__(self, *exc):
        self.path.unlink(missing_ok=True)


def acquire_runtime(job_id, store, lock_directory, provider, now=time.time):
    """Return (target, record) for the job's single runtime, allocating at most once."""
    with JobLock(lock_directory, job_id):
        record = store.load(job_id) or dict(job_id=job_id, request_id=str(uuid.uuid4()),
                                           gpu='T4', shape='STANDARD', status='pending')
        store.save(job_id, record)
        # Reconcile first: the saved request may already own a live runtime.
        status = provider.status(record['request_id'], record['gpu'], record['shape'])
        if status.get('status') == 'confirmed':
            record.update(status='confirmed', runtime=status.get('runtime'), confirmed_at=now())
            store.save(job_id, record)
            return provider.attach(record['request_id'], record['gpu'], record['shape']), record
        if status.get('status') in ('unknown', 'pending'):
            # Never retry while the provider might still hold a runtime.
            raise AllocationError(f'request {record["request_id"]} is {status.get("status")}; reconcile before retrying')
        result = provider.create(record['request_id'], record['gpu'], record['shape'])
        if result.get('status') == 'confirmed':
            record.update(status='confirmed', runtime=result.get('runtime'), confirmed_at=now())
            store.save(job_id, record)
            return provider.attach(record['request_id'], record['gpu'], record['shape']), record
        if result.get('status') == 'unknown':
            # Ambiguous: keep the same request id, do not POST again.
            record.update(status='unknown')
            store.save(job_id, record)
            raise AllocationError(f'request {record["request_id"]} outcome unknown; retry reconciles')
        record.update(status=result.get('status', 'blocked'))
        store.save(job_id, record)
        raise AllocationError(f'allocation {record["status"]}: {result.get("reason", "")}')
