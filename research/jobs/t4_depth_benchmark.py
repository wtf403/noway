import json,sys,time
from pathlib import Path
import cv2,numpy as np,torch
sys.path.insert(0,'/content/noway-depth/Video-Depth-Anything')
from video_depth_anything.video_depth import VideoDepthAnything
source=Path('/content/noway-depth/input.mp4')
cap=cv2.VideoCapture(str(source));frames=[]
while cap.isOpened():
    ok,frame=cap.read()
    if not ok: break
    frames.append(cv2.cvtColor(frame,cv2.COLOR_BGR2RGB)[:360,:640])
cap.release()
if not frames: raise ValueError('No input frames')
model=VideoDepthAnything(encoder='vits',features=64,out_channels=[48,96,192,384])
model.load_state_dict(torch.load('/content/noway-depth/video_depth_anything_vits.pth',map_location='cpu',weights_only=True))
model.to('cuda').eval()
torch.cuda.reset_peak_memory_stats();torch.cuda.synchronize();start=time.perf_counter()
with torch.inference_mode(): depth=model.infer_video_depth(np.asarray(frames),30,input_size=518,device='cuda',fp32=False)[0]
torch.cuda.synchronize();elapsed=time.perf_counter()-start
result={'gpu':torch.cuda.get_device_name(0),'frames':len(frames),'seconds':elapsed,
        'fps':len(frames)/elapsed,'peak_vram_gb':torch.cuda.max_memory_allocated()/1e9,
        'depth_shape':list(np.asarray(depth).shape),'finite':bool(np.isfinite(depth).all())}
Path('/content/noway-depth/result.json').write_text(json.dumps(result,indent=2))
print(json.dumps(result,indent=2))
