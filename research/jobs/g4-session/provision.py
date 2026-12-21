import contextlib,io,ssl,requests
from colab.common import state
from colab.commands.session import _new_once
base=requests.adapters.HTTPAdapter.init_poolmanager
def pool(self,*a,**kw):
    ctx=ssl.create_default_context();ctx.minimum_version=ctx.maximum_version=ssl.TLSVersion.TLSv1_2
    kw['ssl_context']=ctx
    return base(self,*a,**kw)
requests.adapters.HTTPAdapter.init_poolmanager=pool
accounts=state.account_store.list_accounts()
for i,account in enumerate(accounts):
    # Use only accounts with no existing remote assignment. Do not interrupt other work.
    try:
        client=state.get_client(account.id,allow_interactive=False)
        assignments=client.list_assignments()
        if assignments:
            print(f'Account {i+1}: occupied, skipped',flush=True);continue
    except Exception as e:
        print(f'Account {i+1}: unavailable ({type(e).__name__})',flush=True);continue
    buf=io.StringIO()
    print(f'Account {i+1}: requesting G4',flush=True)
    try:
        with contextlib.redirect_stdout(buf),contextlib.redirect_stderr(buf):
            _new_once(session='spatial-lab-g4',gpu='G4',account=account.id)
    except (Exception,SystemExit) as e:
        message=buf.getvalue()
        reason='accelerator rejected' if 'rejected accelerator' in message else type(e).__name__
        print(f'Account {i+1}: {reason}',flush=True)
        continue
    print(f'Account {i+1}: G4 session provisioned as spatial-lab-g4',flush=True)
    break
else:
    raise SystemExit('No available account provisioned G4')
