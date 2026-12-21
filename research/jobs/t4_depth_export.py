import io,json,sys,time
from pathlib import Path
import cv2,numpy as np,torch
sys.path.insert(0,'/content/noway-depth/Video-Depth-Anything')
from video_depth_anything.video_depth import VideoDepthAnything
root=Path('/content/noway-depth')
cap=cv2.VideoCapture(str(root/'input.mp4'));frames=[]
while cap.isOpened():
    ok,frame=cap.read()
    if not ok: break
    frames.append(cv2.cvtColor(frame,cv2.COLOR_BGR2RGB)[:360,:640])
cap.release()
if not frames: raise ValueError('No input frames')
model=VideoDepthAnything(encoder='vits',features=64,out_channels=[48,96,192,384])
model.load_state_dict(torch.load(root/'video_depth_anything_vits.pth',map_location='cpu',weights_only=True))
model.to('cuda').eval()
torch.cuda.reset_peak_memory_stats();torch.cuda.synchronize();start=time.perf_counter()
with torch.inference_mode(): depth=model.infer_video_depth(np.asarray(frames),30,input_size=518,device='cuda',fp32=False)[0]
torch.cuda.synchronize();elapsed=time.perf_counter()-start
depth=np.asarray(depth,np.float32)
if not np.isfinite(depth).all(): raise ValueError('Nonfinite depth')
lo,hi=np.percentile(depth,[1,99]);normalized=np.clip((depth-lo)/max(hi-lo,1e-6),0,1)
np.savez_compressed(root/'depth.npz',depth=normalized,low=lo,high=hi)
result={'gpu':torch.cuda.get_device_name(0),'frames':len(frames),'seconds':elapsed,'fps':len(frames)/elapsed,
 'peak_vram_gb':torch.cuda.max_memory_allocated()/1e9,'depth_shape':list(depth.shape),'finite':True,
 'depth_file_sha256':__import__('hashlib').sha256((root/'depth.npz').read_bytes()).hexdigest()}
(root/'result.json').write_text(json.dumps(result,indent=2));print(json.dumps(result,indent=2))
