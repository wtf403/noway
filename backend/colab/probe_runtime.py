"""Read-only runtime and mounted-model inventory; never print credentials."""
import json
from pathlib import Path
import shutil
import subprocess

report = {'ffmpeg': bool(shutil.which('ffmpeg')), 'ffprobe': bool(shutil.which('ffprobe'))}
p = subprocess.run(['nvidia-smi', '--query-gpu=name,memory.total,driver_version',
                    '--format=csv,noheader'], capture_output=True, text=True, timeout=15)
report['nvidia_smi'] = p.stdout.strip()
try:
    import torch
    report.update(torch=torch.__version__, cuda=torch.version.cuda,
                  cuda_available=torch.cuda.is_available())
except ImportError:
    report['torch'] = 'unavailable'
mount = Path('/content/drive/MyDrive')
report['drive_mounted'] = mount.is_dir()
if mount.is_dir():
    report['vda_weights'] = [str(p) for p in mount.rglob('video_depth_anything_vits.pth')][:20]
print(json.dumps(report, indent=2))
