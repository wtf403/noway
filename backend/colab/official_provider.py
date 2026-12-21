"""Allocation provider backed by the colab CLI's official runtime API.

Wraps only existing CLI functions: create/status/attach go through
``public_runtime`` and ``official_drive_target``, which verify Google's receipt
for the exact account, GPU and shape. Nothing here retries an allocation.
"""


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
        """One allocation POST for this exact persisted request id."""
        _, public = self._modules()
        return public.new_official(account=self.account, gpu=gpu, shape=shape,
                                   request_id=request_id, create=True)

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
