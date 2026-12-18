# Noway model registry

Review artifacts, not worker implementation or a dependency lockfile.

- `registry.json`: exact model/artifact IDs, upstream revision pins, licenses, contracts and candidate pipelines. Null SHA/memory fields mean unknown, not zero. All recipes require execution preflight.
- `inventory.json`: local source hashes, weight scan scope, asset metadata, upstream API revision lookups.
- `test-matrix.json`: planned T4 primary/L4 fallback validation; no invented GPU measurements.
- `depth-track-*-validation.json`: actual local media validation performed in this audit; does not execute models or certify perceptual quality.
- [Full report](../../outputs/video-orchestration/models.md).
- `run-depth-comparator.py`: CUDA-only explicit VDA/DAV2 authoring with model/code pins, SHA verification and execution provenance.
- `requirements-comparator.txt`: candidate added HF dependency pins, keeping Colab CUDA torch runtime. Not a complete environment lock.

Model downloads and execution must pin revisions and actual file hashes. Do not silently substitute DAV2/mock for VDA, BF16 for FP16, or infer peak VRAM from `nvidia-smi` samples. See the report for remaining execution gates and evidence limitations.
