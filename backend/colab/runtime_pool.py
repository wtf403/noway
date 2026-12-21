"""Server-side Colab runtime allocation for one worker job.

Design rules:
- one persisted request id per job, reused after a crash (never a second POST);
- the record is marked ``issued`` *before* the POST, so a crash or lost reply
  can never lead to a second allocation for the same record;
- single-flight per job via an OS ``flock`` that the kernel releases even
  after SIGKILL, held for the whole run;
- an ambiguous allocate response is reconciled against the saved receipt
  before any retry;
- at most one runtime per job, released on exit unless explicitly kept.
The provider is injected so lifecycle tests need no GPU.
"""
import fcntl
import json
import os
from pathlib import Path
import time
import uuid


class AllocationError(RuntimeError):
    pass


class AllocationBlocked(AllocationError):
    """A definite provider refusal (e.g. account not registered); no runtime exists."""

    def __init__(self, message, request_id=None, reason=None):
        super().__init__(message)
        self.request_id, self.reason = request_id, reason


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
    """Exclusive per-job ``flock``; released by the OS if the process dies."""

    def __init__(self, directory, job_id):
        self.directory, self.job_id = Path(directory), job_id

    def __enter__(self):
        self.directory.mkdir(parents=True, exist_ok=True)
        self.path = self.directory / f'{self.job_id}.lock'
        self.handle = self.path.open('a+')
        try:
            fcntl.flock(self.handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.handle.close()
            raise AllocationError(f'job {self.job_id} is already being processed') from None
        self.handle.seek(0)
        self.handle.truncate()
        self.handle.write(str(os.getpid()))
        self.handle.flush()
        return self

    def __exit__(self, *exc):
        fcntl.flock(self.handle, fcntl.LOCK_UN)
        self.handle.close()


def acquire_runtime(job_id, store, provider, now=time.time):
    """Return (target, record) for the job's single runtime, allocating at most once.

    Caller must already hold the job's :class:`JobLock`.
    """
    record = store.load(job_id)
    if record is None:
        record = dict(job_id=job_id, request_id=str(uuid.uuid4()), gpu='T4',
                      shape='STANDARD', status='new', issued=False)
        store.save(job_id, record)
    # Reconcile first: this request may already own a live runtime.
    status = provider.status(record['request_id'], record['gpu'], record['shape'])
    if status.get('status') == 'confirmed':
        record.update(status='confirmed', runtime=status.get('runtime'), confirmed_at=now())
        store.save(job_id, record)
        return provider.attach(record['request_id'], record['gpu'], record['shape']), record
    if record.get('issued'):
        # A POST may already have happened for this record. Never create again,
        # even if the provider now reports absent: only an operator who has
        # verified the request is terminal may reset it.
        record.update(status=status.get('status', 'unknown'), last_seen=now())
        store.save(job_id, record)
        raise AllocationError(
            f'request {record["request_id"]} was issued and now reads '
            f'{status.get("status")!r}; refusing to allocate again without a verified reset')
    if status.get('status') in ('unknown', 'pending'):
        raise AllocationError(f'request {record["request_id"]} is {status.get("status")}; reconcile before retrying')
    # Brand-new, never-issued record: persist intent before the single POST.
    record.update(issued=True, status='issued', issued_at=now())
    store.save(job_id, record)
    try:
        result = provider.create(record['request_id'], record['gpu'], record['shape'])
    except BaseException as error:
        # Keep issued=True: a crash or lost reply must reconcile, not re-POST.
        record.update(status='unknown', error=type(error).__name__)
        store.save(job_id, record)
        raise
    if result.get('status') == 'confirmed':
        record.update(status='confirmed', runtime=result.get('runtime'), confirmed_at=now())
        store.save(job_id, record)
        return provider.attach(record['request_id'], record['gpu'], record['shape']), record
    if result.get('status') == 'unknown':
        record.update(status='unknown')
        store.save(job_id, record)
        raise AllocationError(f'request {record["request_id"]} outcome unknown; retry reconciles')
    record.update(status=result.get('status', 'blocked'))
    store.save(job_id, record)
    raise AllocationBlocked(f'allocation {record["status"]}: {result.get("reason", "")}',
                            request_id=record['request_id'], reason=result.get('reason'))


def reset_request(store, job_id, provider, operator_confirmed_terminal=False):
    """Allow one new allocation only after a human verified the old request is dead."""
    record = store.load(job_id)
    if record is None:
        return None
    if not operator_confirmed_terminal:
        raise AllocationError('reset requires an operator who verified the request is terminal')
    status = provider.status(record['request_id'], record['gpu'], record['shape'])
    if status.get('status') == 'confirmed':
        raise AllocationError('request still owns a runtime; release it before resetting')
    store.path(job_id).unlink(missing_ok=True)
    return status


def mark_released(store, job_id, provider, request_id):
    """Persist a terminal state after a verified release, so a retry may reallocate once.

    Only called once the release itself succeeded. If the provider still shows a
    runtime (or its status is unknown), nothing is changed: an uncertain release
    must never allow a second allocation.
    """
    record = store.load(job_id)
    if record is None or record.get('request_id') != request_id:
        return 'no-matching-record'
    status = provider.status(record['request_id'], record['gpu'], record['shape'])
    if status.get('status') == 'confirmed':
        return 'still-confirmed'
    if status.get('status') != 'absent':
        return f'uncertain:{status.get("status")}'
    record.update(status='released', issued=False, released_at=time.time(),
                  previous_request=request_id, request_id=str(uuid.uuid4()))
    store.save(job_id, record)
    return 'terminal'
