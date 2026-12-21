"""Allocation provider backed by the colab CLI's official runtime API.

Wraps only existing CLI functions: create/status/attach go through
``public_runtime`` and ``official_drive_target``, which verify Google's receipt
for the exact account, GPU and shape. Nothing here retries an allocation.
"""
from runtime_pool import AllocationError


class OfficialProvider:
    def __init__(self, account, src=None):
        self.account = account
        if src:
            import sys
            if src not in sys.path:
                sys.path.insert(0, src)

    def _modules(self):
        from colab.commands import official_drive_target as official
        from colab.commands import public_runtime as public
        return official, public

    def status(self, request_id, gpu, shape):
        """Read-only status of an already-submitted request; never allocates."""
        official, public = self._modules()
        try:
            target = official.resolve(self.account, request_id, gpu, shape)
        except Exception as error:
            name = type(error).__name__
            reason = getattr(error, 'status', '') or str(error)[:120]
            if 'not_confirmed' in str(reason) or 'unverified' in str(reason) or 'absent' in str(reason):
                return dict(status='absent', reason=reason, error=name)
            return dict(status='unknown', reason=reason, error=name)
        return dict(status='confirmed', runtime=target.runtime, endpoint=target.endpoint)

    def create(self, request_id, gpu, shape):
        """One allocation POST for this exact persisted request id.

        The CLI prints its JSON result and may then exit nonzero, so the
        printed payload and the exit status are captured as the result
        instead of the function silently returning ``None``.
        """
        import contextlib
        import io
        import json
        _, public = self._modules()
        buffer = io.StringIO()
        exit_status = None
        with contextlib.redirect_stdout(buffer):
            try:
                public.new_official(account=self.account, gpu=gpu, shape=shape,
                                    request_id=request_id, create=True)
            except BaseException as error:  # typer.Exit derives from Exception
                exit_status = getattr(error, 'exit_code', None)
                if exit_status is None:
                    exit_status = getattr(error, 'code', None)
                if not isinstance(error, (SystemExit, Exception)):
                    raise
            else:
                exit_status = 0
        payload = None
        for line in reversed(buffer.getvalue().splitlines()):
            line = line.strip()
            if line.startswith('{'):
                try:
                    payload = json.loads(line)
                    break
                except ValueError:
                    continue
        if payload is None:
            return dict(status='unknown', reason=f'CLI exit {exit_status} without a JSON result')
        result = dict(payload)
        result['exit_status'] = exit_status
        return result

    def attach(self, request_id, gpu, shape):
        from colab.commands import official_drive_target as official
        return official.resolve(self.account, request_id, gpu, shape)

    def release(self, target):
        """Release the runtime this job owns; other assignments are untouched."""
        from colab.auth import AuthProvider, get_inventory_credentials
        from colab.client import Client, Prod
        from colab.common import state
        accounts = [a for a in state.account_store.list_accounts() if a.id == self.account]
        if not accounts:
            raise AllocationError(f'no registered account {self.account} for release')
        account = accounts[0]
        auth = get_inventory_credentials(AuthProvider(account.auth_provider), account.token_path)
        with auth as session:
            Client(Prod(), session, authuser_index=account.authuser_index).unassign(target.endpoint)
