#!/usr/bin/env python3
"""Run pinned DAV2/VDA methods through the existing depth-track authoring code.

CUDA only. Does not claim performance until actually executed. Run each method
in a fresh process/output directory. No mock or automatic model fallback.
"""
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import time

VDA_COMMIT = '4f5ae23172ba60fd7bc11ef671cca678842c7072'
VDA_REV = '256875362cff76724b920335dfb4b29dd611f66e'
VDA_SHA = '13379300b739e659f076a59d52e9801bd8d38c541a7e71f73bbca4dcfb013609'
DAV2_REV = '5426e4f0f36572d16453bbda7a8389317b1bef99'
DAV2_SHA = '3152477ce0d8d6978d76b995120de97cb5b928701fd0f817769f59e249a16b70'


def sha(path):
    h = hashlib.sha256()
    with Path(path).open('rb') as f:
        for block in iter(lambda: f.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--method', choices=['dav2-small', 'vda-small'], required=True)
    p.add_argument('--repo', type=Path, default=Path(__file__).resolve().parents[2])
    p.add_argument('--input', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--cache', type=Path, required=True)
    p.add_argument('--vda-root', type=Path)
    p.add_argument('--expected-gpu', choices=['T4', 'L4'], default='T4')
    a = p.parse_args()
    if not a.input.is_file():
        p.error('input must be an existing normalized full-shot video')
    if a.output.exists() and any(a.output.iterdir()):
        p.error('use a fresh empty output directory per benchmark')
    import torch
    from huggingface_hub import hf_hub_download, snapshot_download
    if not torch.cuda.is_available():
        raise RuntimeError('CUDA required; CPU fallback forbidden')
    gpu = torch.cuda.get_device_name(0)
    if a.expected_gpu.lower() not in gpu.lower():
        raise RuntimeError(f'Expected {a.expected_gpu}, found {gpu}')
    code = a.repo.resolve() / 'swift/Scripts/build-video-depth.py'
    spec = importlib.util.spec_from_file_location('noway_depth_authoring', code)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    checkpoint = None
    if a.method == 'vda-small':
        if a.vda_root is None:
            p.error('--vda-root pinned git checkout required for vda-small')
        vda = a.vda_root.resolve()
        actual = subprocess.check_output(['git', '-C', str(vda), 'rev-parse', 'HEAD'], text=True).strip()
        if actual != VDA_COMMIT:
            raise RuntimeError(f'VDA commit mismatch: {actual}')
        if subprocess.check_output(['git', '-C', str(vda), 'status', '--porcelain'], text=True).strip():
            raise RuntimeError('VDA checkout must be clean, including untracked files')
        checkpoint = Path(hf_hub_download('depth-anything/Video-Depth-Anything-Small',
                          filename='video_depth_anything_vits.pth', revision=VDA_REV, cache_dir=a.cache))
        expected = VDA_SHA
    else:
        snapshot = Path(snapshot_download('depth-anything/Depth-Anything-V2-Small-hf',
                          revision=DAV2_REV, cache_dir=a.cache,
                          allow_patterns=['config.json', 'preprocessor_config.json', 'model.safetensors']))
        checkpoint = snapshot / 'model.safetensors'
        expected = DAV2_SHA
        # This explicit local snapshot is used by local_files_only=True loader.
        module.DAV2_MODEL = str(snapshot)
        vda = Path('.')
    actual_sha = sha(checkpoint)
    if actual_sha != expected:
        raise RuntimeError('Checkpoint SHA256 mismatch')
    a.output.mkdir(parents=True, exist_ok=True)
    provenance = dict(method=a.method, gpu=gpu, torch=torch.__version__, cuda=torch.version.cuda,
                      checkpoint_sha256=actual_sha, model_revision=VDA_REV if a.method=='vda-small' else DAV2_REV,
                      vda_code_revision=VDA_COMMIT if a.method=='vda-small' else None,
                      source_sha256=sha(a.input), authoring_sha256=sha(code), status='running',
                      precision='VDA upstream CUDA autocast FP16' if a.method=='vda-small' else 'DAV2 existing loader FP32',
                      limitations=['GPU allocated/reserved includes load and authoring; not pure-network timing',
                                   'No quality or metric-depth claim; run media validator after authoring'])
    report = a.output / 'comparator-provenance.json'
    report.write_text(json.dumps(provenance, indent=2)+'\n')
    with (a.output/'environment.txt').open('w') as f:
        subprocess.run([sys.executable,'-m','pip','freeze'],stdout=f,check=True)
    args = argparse.Namespace(device='cuda', fps=None, seconds=None, long_edge=None,
              input_size=518, depth_backend='vda' if a.method=='vda-small' else 'dav2',
              vda_root=str(vda), vda_checkpoint=str(checkpoint), vda_encoder='vits',
              vda_mode='streaming', mock_depth=False, input_label=a.input.name)
    torch.cuda.reset_peak_memory_stats()
    torch.cuda.synchronize()
    start = time.perf_counter()
    try:
        module.build(a.input.resolve(), a.output.resolve(), args)
        torch.cuda.synchronize()
        provenance['status'] = 'authoring-complete-unvalidated'
    except BaseException as e:
        provenance['status'] = 'failed'
        provenance['error_type'] = type(e).__name__
        raise
    finally:
        provenance.update(elapsed_seconds=time.perf_counter()-start,
                          peak_allocated_bytes=torch.cuda.max_memory_allocated(),
                          peak_reserved_bytes=torch.cuda.max_memory_reserved())
        report.write_text(json.dumps(provenance, indent=2)+'\n')


if __name__ == '__main__':
    main()
