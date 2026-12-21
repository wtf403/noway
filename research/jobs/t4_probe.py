import json, platform, shutil, subprocess
import torch
info = {
    'python': platform.python_version(),
    'torch': torch.__version__,
    'cuda_available': torch.cuda.is_available(),
    'cuda': torch.version.cuda,
}
if torch.cuda.is_available():
    info['gpu'] = torch.cuda.get_device_name(0)
    info['vram_gb'] = round(torch.cuda.get_device_properties(0).total_memory / 1e9, 1)
try:
    info['nvidia_smi'] = subprocess.check_output(
        ['nvidia-smi', '--query-gpu=name,memory.total,driver_version', '--format=csv,noheader'], text=True).strip()
except Exception as exc:
    info['nvidia_smi_error'] = type(exc).__name__
info['disk_free_gb'] = round(shutil.disk_usage('/content').free / 1e9, 1)
print(json.dumps(info, indent=2))
