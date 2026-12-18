# Noway Colab: one interactive job

`noway-depth.ipynb` runs a single real VDA Small depth conversion on a T4
(default) or a separately selected L4. It does not poll forever or install a
queue daemon. No synthetic/CPU fallback can publish ready.

Prepare one account's mounted Drive:

```
MyDrive/Noway/
  source/backend/colab/{worker.py,interactive.py}
  source/swift/Scripts/build-video-depth.py
  source/swift/converter/spatial_converter/...
  weights/video_depth_anything_vits.pth
  jobs/{job.json,input.mp4}
  results/
```

Upload this notebook through Colab's supported UI, select T4, and run setup.
Code and weights are staged on `/content`; outputs are copied to a hidden
sibling, hash checked, then renamed. Consumers must require result.json
status=ready: Drive FUSE does not provide a cross-client transaction guarantee.
An interrupted hidden directory is never a completed result. Existing job IDs
are never overwritten. Use a new job ID for retries.

Use a real trimmed clip of at most 15 seconds, 30 fps and 1280 pixels on the
long edge for smoke runs. The converter keeps decoded RGB/depth frames in
host memory even in streaming model mode. Larger workloads need a separate
resource policy; this worker rejects them before decoding. Inference timeout
is 1800 seconds, configurable up to 3600. Elapsed time includes setup and I/O;
it is not an inference latency benchmark. No peak VRAM claim is made.

Option A reads a schema_version=1 `vda-depth-v1` job, as in
`job.example.json`. Option B prompts for an HTTPS backend origin and a secret
with getpass, claims one `depth-video-v1` job and uses the external worker API:

- POST /v1/worker/claim `{worker_id, formats:["depth-video-v1"]}`; 204 means idle.
- GET claim.source.url with X-Lease-Token; same origin only, no redirects.
- POST /v1/worker/jobs/{id}/heartbeat `{lease_token,progress}` every 120 seconds.
- POST .../result multipart fields `lease_token`, `bundle` (ZIP adjacent files).
- POST .../fail `{lease_token,error}` on a current-lease failure.

All endpoints require the worker Bearer token. A lost lease prevents result
upload; heartbeat ends when this call returns. An already-running converter
may finish locally after heartbeat failure; no stale result is published to
the backend. The backend validates ZIP contents and manifests before ready.

## Provenance and dependencies

VDA code is pinned to 4f5ae23172ba60fd7bc11ef671cca678842c7072.
The weight SHA256 is
13379300b739e659f076a59d52e9801bd8d38c541a7e71f73bbca4dcfb013609,
HF repo revision 256875362cff76724b920335dfb4b29dd611f66e.
These are upstream metadata pins, not proof of a security audit or GPU run.

Sources:
https://github.com/DepthAnything/Video-Depth-Anything/tree/4f5ae23172ba60fd7bc11ef671cca678842c7072
https://huggingface.co/depth-anything/Video-Depth-Anything-Small/blob/256875362cff76724b920335dfb4b29dd611f66e/video_depth_anything_vits.pth

The upstream requirements pin torch 2.1.1 and xformers 0.0.23. The notebook
preserves Colab's installed CUDA torch instead of replacing its runtime with
these historical binaries. Minimal dependencies are installed; exact
compatibility is unproven until an actual runtime smoke. Save pip freeze
from the notebook after a real run. Result records actual GPU, CUDA/torch,
VDA revision, converter/input/weight hashes and elapsed time.

## Runtime rules

https://research.google.com/colaboratory/faq.html (checked 2026-12-15) says
GPU type, capacity and session limits vary. T4 selection is a preference,
not a capacity reservation. Drive consent may be required for every fresh
runtime; one account does not guarantee permanent consent. Free distributed
workers and noninteractive remote control have restrictions. User premium
status alone does not establish a specific plan or positive compute balance.
Long-lived production processing belongs on a suitable GPU host.

Router Plus references inspected: providers/colab/guest/worker.py,
drive_auth.py and serve_llm.py. The model path/local staging idea applies;
GGUF discovery, bore inference serving and multi-account fleet behavior do
not belong in this notebook. The user's later explicit instruction permits
using the existing google-colab-cli for the bounded runtime test. It is not
a new browser automation fallback. Do not copy tokens or print credentials.

## Local verification

Run from this directory:

```
../.venv/bin/python -m unittest discover -s . -v
```

CPU-only tests check failed CUDA admission, checksum mismatch, unsafe job ID,
timeout bounds, overwrite protection, and notebook cell syntax. They do not
prove VDA inference or T4/L4 performance.

## Local CLI controller

`cli_worker.py` implements one request-driven backend job via an existing
authorized `colab` CLI session. It reads a token file without printing it,
allows HTTP only for loopback backend origins, advertises one exact pipeline,
keeps a bounded heartbeat, verifies upload hash/size, transfers a minimal
source archive plus real clip, normalizes it, executes the pinned comparator,
fetches a flat ZIP and posts it to the original backend lease.

Example (start only with a real queued job and a ready session):

```
../.venv/bin/python cli_worker.py --session noway-depth-t4 \
  --token-file ../state/external-integration/worker-token --seconds 2
```

The controller has completed real VDA and DAV2 request-driven GPU jobs on T4,
including a full 5.533s clip and a published job on the persistent backend.
Evidence lives under evidence/t4-*-request-001 and evidence/request-persistent.
These single runs measure total authoring and CUDA allocator peaks, not model
quality or pure inference latency. Mounted Drive persistence remains unverified
because the selected account token lacks Drive scope.
