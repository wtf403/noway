import os, subprocess
from pathlib import Path
root=Path('/content/noway-depth')
root.mkdir(parents=True,exist_ok=True)
repo=root/'Video-Depth-Anything'
if not repo.exists():
    subprocess.run(['git','clone','--depth','1','https://github.com/DepthAnything/Video-Depth-Anything.git',str(repo)],check=True)
weights=root/'video_depth_anything_vits.pth'
if not weights.exists():
    subprocess.run(['curl','-fL','https://huggingface.co/depth-anything/Video-Depth-Anything-Small/resolve/main/video_depth_anything_vits.pth','-o',str(weights)],check=True)
print(repo, weights.stat().st_size)
