"""Isolated real GPU HTTP job; requires an existing authorized CLI session."""
import argparse
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import sys
import time
import uuid
import requests

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--method', choices=['vda-small','dav2-small'], default='vda-small')
p.add_argument('--input', type=Path)
p.add_argument('--session', default='noway-depth-t4')
p.add_argument('--gpu', choices=['T4','L4'], default='T4')
p.add_argument('--seconds', type=float, default=2)
p.add_argument('--evidence', type=Path, required=True)
a = p.parse_args()
repo = Path(__file__).resolve().parents[2]
a.evidence.mkdir(parents=True, exist_ok=False)
token = secrets.token_urlsafe(32)
token_file = a.evidence / 'worker-token'
token_file.write_text(token)
token_file.chmod(0o600)
with socket.socket() as sock:
    sock.bind(('127.0.0.1', 0))
    port = sock.getsockname()[1]
origin = f'http://127.0.0.1:{port}'
env = dict(os.environ, NOWAY_PROCESSING_MODE='external', NOWAY_WORKER_TOKEN=token,
           NOWAY_STATE_DIR=str(a.evidence / 'state'))
server_log = (a.evidence / 'server.log').open('w')
server = subprocess.Popen([sys.executable,'-m','app','--host','127.0.0.1','--port',str(port)],
                          cwd=repo/'backend',env=env,stdout=server_log,stderr=subprocess.STDOUT)
try:
    for _ in range(100):
        if server.poll() is not None:
            raise RuntimeError('Isolated backend exited')
        try:
            if requests.get(origin+'/health',timeout=2).status_code == 200:
                break
        except requests.RequestException:
            pass
        time.sleep(.1)
    else:
        raise RuntimeError('Isolated backend not ready')
    with (a.input or repo/'swift/vidoes/2.mp4').open('rb') as clip:
        response=requests.post(origin+'/v1/jobs',data=dict(format='depth-video-v1',
            pipeline={'vda-small':'vda-depth-v1','dav2-small':'dav2-depth-v1'}[a.method],
            client_id=str(uuid.uuid4()), city='Colab GPU E2E'),files={'video':('input.mp4',clip,'video/mp4')},timeout=30)
    response.raise_for_status()
    job=response.json()
    (a.evidence/'submitted.json').write_text(json.dumps(job,indent=2))
    command=[sys.executable,str(Path(__file__).with_name('cli_worker.py')),'--backend',origin,
        '--token-file',str(token_file),'--session',a.session,'--method',a.method,
        '--gpu',a.gpu,'--seconds',str(a.seconds),'--evidence',str(a.evidence/'requests')]
    with (a.evidence/'controller.log').open('w') as log:
        completed=subprocess.run(command,stdout=log,stderr=subprocess.STDOUT,timeout=2400)
    result=requests.get(origin+'/v1/jobs/'+job['id'],timeout=30).json()
    (a.evidence/'result.json').write_text(json.dumps(result,indent=2))
    print(json.dumps(dict(controller_exit=completed.returncode,job=result,evidence=str(a.evidence)),indent=2))
    if completed.returncode or result['status']!='ready':
        raise RuntimeError('GPU request E2E failed; inspect saved logs')
finally:
    server.terminate()
    try: server.wait(timeout=15)
    except subprocess.TimeoutExpired: server.kill(); server.wait()
    server_log.close()
    token_file.unlink(missing_ok=True)
