import subprocess,json,platform
import torch
info={'requested_gpu':'G4','python':platform.python_version(),'torch':torch.__version__,'cuda':torch.version.cuda,'available':torch.cuda.is_available()}
info['nvidia_smi']=subprocess.check_output(['nvidia-smi','--query-gpu=name,memory.total,driver_version,uuid','--format=csv,noheader'],text=True).strip()
if not info['available']: raise RuntimeError('No CUDA GPU')
info['device']=torch.cuda.get_device_name(0)
a=torch.randn((1024,1024),device='cuda');torch.cuda.synchronize();b=a@a;torch.cuda.synchronize()
info['matmul_finite']=bool(torch.isfinite(b).all().item())
print(json.dumps(info,indent=2))
