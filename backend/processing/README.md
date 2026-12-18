# Video normalization

Run before model inference:

```sh
python3 backend/processing/normalize_video.py swift/vidoes/1.mp4 \
  --output-dir /tmp/noway-normalized-1 --seconds 2 --fps 30 --long-edge 480
```

The new output directory is published atomically and contains `source.mp4` and `normalization.json`. The receipt distinguishes original upload hash from packaged source hash. The model pipeline must hash the normalized source for manifest `sourceSHA256`; keep upload provenance separately.

This explicit smoke helper caps input at 512 MiB, selected duration at 15 seconds, target FPS at 30 and output long edge at 1280. Longer clips require an explicit short `--seconds` selection; the original upload is preserved. ffmpeg autorotation is baked into pixels; output geometry, zero-origin CFR PTS and absence of rotation metadata are verified. Audio is retained as AAC when present. Source image detail is re-encoded as H264 yuv420p; this is an SDR test path. Detected PQ/HLG/BT.2020 input is rejected until an explicit tone-mapping recipe exists; HDR tone mapping is not certified. Existing output directories are never overwritten.

CPU verification: a real clip produced 60 frames at 30 fps. A fixture made from the real second clip with an injected 90-degree display matrix produced 480x270 pixels, 30 CFR frames, no remaining rotation, and refused overwrite. Evidence: `outputs/video-orchestration/normalization-check.json`. These are media checks, not GPU inference.
