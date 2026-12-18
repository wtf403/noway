# HTTP artifact roundtrip

Run with the backend virtualenv:

```sh
backend/.venv/bin/python backend/integration/http_roundtrip.py \
  --asset-dir swift/App/DepthTracks/2 \
  --evidence-dir /tmp/noway-http-replay
```

This starts an isolated loopback backend with a fresh temporary database and secret, replays an existing artifact bundle, and stops that isolated server after verification. It does not alter the running service on port 8001, original fixtures, or Google sessions. It uses actual HTTP, source upload/download SHA checks, lease/heartbeat, bounded media publication validation, complete ready scene, every returned artifact hash, Range 206, allowed CORS and stale-lease 409. The evidence directory is new and never overwritten. Logs do not include secret tokens.

Old splat fixtures lack sourceSHA256. For these only, the submitted manifest copy is augmented with the actual bundled source hash and the report records that transformation; original files remain unchanged. A legacy fixture with no hash was correctly rejected by the new external publication gate before this explicit augmentation.

`is_mock=false` only describes the external serving mode. Replaying existing media is **not proof of new GPU inference**, upload-to-scene reconstruction fidelity, browser rendering, or iPhone playback. The report labels this boundary explicitly.

Successful current reports:
- `outputs/video-orchestration/http-depth-replay/report.json`
- `outputs/video-orchestration/http-splat-replay-v2/report.json`
