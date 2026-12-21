import hashlib,json,platform,time,sys
from pathlib import Path
import cv2,numpy as np,torch
sys.path.insert(0,'/content/noway-depth/Video-Depth-Anything')
from video_depth_anything.video_depth import VideoDepthAnything
root=Path('/content/noway-depth');source=root/'input.mp4';checkpoint=root/'video_depth_anything_vits.pth'
cap=cv2.VideoCapture(str(source));frames=[]
while cap.isOpened():
    ok,frame=cap.read()
    if not ok:break
    frames.append(cv2.resize(cv2.cvtColor(frame,cv2.COLOR_BGR2RGB),(360,640),interpolation=cv2.INTER_AREA))
cap.release()
if len(frames)!=166:raise RuntimeError(f'expected 166 frames, got {len(frames)}')
model=VideoDepthAnything(encoder='vits',features=64,out_channels=[48,96,192,384]);model.load_state_dict(torch.load(checkpoint,map_location='cpu',weights_only=True));model.to('cuda').eval();torch.cuda.reset_peak_memory_stats();started=time.perf_counter()
with torch.inference_mode():depth=np.asarray(model.infer_video_depth(np.asarray(frames),30,input_size=518,device='cuda',fp32=False)[0],dtype=np.float32)
torch.cuda.synchronize();elapsed=time.perf_counter()-started
if not np.isfinite(depth).all():raise RuntimeError('Nonfinite depth')
np.savez_compressed(root/'portrait-depth.npz',depth=depth)
result={'gpu':torch.cuda.get_device_name(0),'frames':len(frames),'seconds':elapsed,'fps':len(frames)/elapsed,'peak_vram_gb':torch.cuda.max_memory_allocated()/1e9,'depth_shape':list(depth.shape),'source_shape':list(np.asarray(frames).shape),'finite':True,'depth_file_sha256':hashlib.sha256((root/'portrait-depth.npz').read_bytes()).hexdigest()}
(root/'portrait-result.json').write_text(json.dumps(result,indent=2));print(json.dumps(result,indent=2))
