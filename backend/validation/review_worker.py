#!/usr/bin/env python3
"""Independent isolated invalid-media publication probe; never uses repo state."""
import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import zipfile

ROOT=Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT/'backend'))
from app.config import Settings
from app.main import create_app
from fastapi.testclient import TestClient
from validate import sha256


def main():
    report={'workerSHA256':sha256(ROOT/'backend/app/worker.py'),'execution':'isolated local API, synthetic invalid bytes; no GPU'}
    token='independent-qa-only-'+('x'*32)
    headers={'Authorization':'Bearer '+token}
    with tempfile.TemporaryDirectory(prefix='noway-worker-qa-') as d:
        state=Path(d)
        settings=Settings(state_dir=state,db_path=state/'qa.sqlite',upload_dir=state/'uploads',
                          processing_mode='external',worker_token=token)
        with TestClient(create_app(settings)) as c:
            job=c.post('/v1/jobs',files={'video':('input.mp4',b'qa original','video/mp4')},data={'format':'depth-video-v1'}).json()['id']
            lease=c.post('/v1/worker/claim',headers=headers,json={'worker_id':'independent-qa','formats':['depth-video-v1']}).json()['lease_token']
            m=json.loads((ROOT/'swift/App/DepthTracks/1/manifest.json').read_text())
            invalid=b'this is not a video'
            m.update(sourceSHA256=hashlib.sha256(invalid).hexdigest())
            z=io.BytesIO()
            with zipfile.ZipFile(z,'w') as archive:
                archive.writestr('manifest.json',json.dumps(m))
                archive.writestr(m['source'],invalid)
                archive.writestr(m['depth'],b'not hevc depth')
            response=c.post(f'/v1/worker/jobs/{job}/result',headers=headers,data={'lease_token':lease},
                            files={'bundle':('qa.zip',z.getvalue(),'application/zip')})
            status=c.get(f'/v1/jobs/{job}').json()
            report.update(httpStatus=response.status_code,response=response.json(),jobStatus=status['status'],
                          publishedInvalidMedia=status['status']=='ready',
                          resultDirectoryExists=(settings.result_dir/job).exists())
    path=Path(__file__).parent/'results/worker-invalid-media.json'
    path.write_text(json.dumps(report,indent=2)+'\n')
    print(json.dumps({k:v for k,v in report.items() if k!='response'}))

if __name__=='__main__':main()
