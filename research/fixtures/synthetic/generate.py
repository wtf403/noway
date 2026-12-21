import json
from pathlib import Path
import cv2
import numpy as np

root=Path(__file__).parent/'pole-road'
reference=root/'reference'
root.mkdir(parents=True,exist_ok=True)
reference.mkdir(parents=True,exist_ok=True)
width,height,frames,layers=180,320,6,2
out=np.zeros((frames,layers,2,height,width,4),np.uint8)
fx=fy=150.; cx,cy=width/2,height/2
near,far=.2,1.
truth=[]
reference_frames=[]
for frame in range(frames):
    t=frame/(frames-1)
    x,y=np.meshgrid(np.arange(width),np.arange(height))
    # Road recedes into the distance. Pole sits in front of it.
    road_z=.45+.45*(y/(height-1))
    pole_z=np.full((height,width),.25,np.float32)
    pole_alpha=np.zeros((height,width),np.float32)
    pole_alpha[:,72:108]=1
    pole_alpha[:75]=0
    pole_alpha[280:]=0
    shift=int(round(t*5))
    pole_alpha=np.roll(pole_alpha,shift,axis=1)
    pole_z=np.roll(pole_z,shift,axis=1)
    road=np.zeros((height,width,3),np.uint8)
    road[:]=[115,150,180]
    road[:,:,0]=np.clip(80+y/3,0,255)
    road[::18]=[210,210,210]
    pole=np.zeros_like(road);pole[:]=[60,90,130]
    for layer,colour,z,a in [(0,road,road_z,np.ones_like(road_z)),(1,pole,pole_z,pole_alpha)]:
        out[frame,layer,0,:,:,:3]=colour
        out[frame,layer,0,:,:,3]=np.rint(a*255)
        d=np.rint(z*65535).astype(np.uint16)
        out[frame,layer,1,:,:,0]=d>>8;out[frame,layer,1,:,:,1]=d&255
        out[frame,layer,1,:,:,2]=255
    truth.append(float((pole_z[0,0]-road_z[-1,-1])))
    if frame in (0,2,5):
        # Ground-truth right-eye view, rendered independently from the same geometry.
        eye_x=3.0
        xx_new=np.arange(width)[None,:] + eye_x*(1/(road_z+.05)-1/1.05)*fx
        src=np.clip(np.rint(xx_new),0,width-1).astype(int)
        view=road[np.arange(height)[:,None],src]
        for row in range(height):
            for col in range(width):
                x0=int(min(width-1,max(0,round(col-eye_x*(1/(pole_z[row,col]+.05)-1/1.05)*fx))))
                if pole_alpha[row,x0]>.5: view[row,col]=[60,90,130]
        reference_frames.append((frame,view))
(root/'frames.bin').write_bytes(out.tobytes())
info=dict(width=width,height=height,pts=[i/30 for i in range(frames)],title='pole-road',source='synthetic',layers=layers)
(root/'cache.json').write_text(json.dumps(info))
shots=[]
for frame in [0,2,5]:
  for x,y in [(0,0),(1,0),(-1,0),(0,1),(0,-1),(.7,-.7)]:
    shots.append(dict(frame=frame,x=x,y=y,range=12,mode=4,debug=0,focus=.4,stride=1,threshold=2))
(root/'shots.json').write_text(json.dumps(shots))
for frame,image in reference_frames:
    name=f'right-{frame:03d}.png'
    cv2.imwrite(str(reference/name),cv2.cvtColor(image,cv2.COLOR_RGB2BGR))
