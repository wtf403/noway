#!/usr/bin/env python3
"""CPU decode smoke and negative validator checks; does not run models."""
import hashlib
import json
from pathlib import Path
import platform
import subprocess
import tempfile
import time
from validate import ROOT, validate, AssetError, sha256

out = Path(__file__).parent / 'results'
out.mkdir(exist_ok=True)
start = time.perf_counter()
inputs = []
for path in sorted((ROOT/'swift/vidoes').glob('*.mp4')):
    probe = subprocess.run(['ffprobe','-v','error','-select_streams','v:0','-show_entries',
        'stream=width,height,avg_frame_rate,duration:format=duration','-of','json',str(path)],
        check=True,capture_output=True,text=True)
    inputs.append(dict(path=str(path.relative_to(ROOT)),sha256=sha256(path),probe=json.loads(probe.stdout)))
source = ROOT/'swift/vidoes/1.mp4'
command = ['ffmpeg','-v','error','-i',str(source),'-map','0:v:0','-frames:v','8',
           '-vf','scale=160:284','-pix_fmt','rgb24','-f','rawvideo','-']
r = subprocess.run(command,check=True,capture_output=True)
assert len(r.stdout) == 8*160*284*3
negative = []
base = json.loads((ROOT/'swift/App/DepthTracks/2/manifest.json').read_text())
for name, changes in [('traversal',{'depth':'../depth.mp4'}),
                      ('nested',{'depth':'nested/depth.mp4'}),
                      ('invalid-clock',{'fps':0}),
                      ('partial-layers',{'foregroundAlpha':None}),
                      ('metric-claim',{'metricCalibration':True})]:
    with tempfile.TemporaryDirectory() as d:
        m = dict(base,**changes)
        (Path(d)/'manifest.json').write_text(json.dumps(m))
        try:
            validate(d)
        except AssetError as e:
            negative.append(dict(case=name,rejected=True,error=str(e)))
        else:
            raise AssertionError('Accepted '+name)
report = dict(execution='CPU smoke only; no GPU inference',host=platform.platform(),
              elapsedSeconds=time.perf_counter()-start,inputs=inputs,
              decode=dict(command=command,frames=8,width=160,height=284,bytes=len(r.stdout),
                          rgbSHA256=hashlib.sha256(r.stdout).hexdigest()),negative=negative)
(out/'cpu-smoke.json').write_text(json.dumps(report,indent=2)+'\n')
print(json.dumps(dict(inputs=len(inputs),decodedFrames=8,rejections=len(negative))))
