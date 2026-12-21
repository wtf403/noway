# Noway processing backend

Local HTTP v1 service for the Noway app. It defaults to a **mock** processor: uploaded
clips are validated and stored, a job simulates processing for a few seconds,
and a ready job returns one of the **bundled sample outputs** (splat32 sequence
or depth track) exactly as the Swift app expects them. Uploads are never
converted and never served back.

## Requirements

- Python 3.11+ (this checkout uses the coordinator-managed virtualenv
  `backend/.venv`, created with uv: **Python 3.13.12**).
- Dependencies from `requirements.txt`:
  `fastapi`, `uvicorn`, `python-multipart`. Tests additionally use `pytest` and
  `httpx` (owned by `backend/tests`).

The interpreter for every command below is `backend/.venv/bin/python`; a
system `python3` may lack the dependencies.

## Run

From `backend/`:

```sh
.venv/bin/python -m app --host 0.0.0.0 --port 8000
# or
.venv/bin/uvicorn app.main:app --host 0.0.0.0 --port 8000
```

Binding `0.0.0.0` makes `/health` reachable over the LAN (`http://<host>.local:8000/health`).
The service keeps no other hostname assumptions; the app resolves relative
media URLs against its configured base URL.

## External worker API

Set `NOWAY_PROCESSING_MODE=external` and a random `NOWAY_WORKER_TOKEN` in the environment. The service never simulates completion in this mode. Workers authenticate with `Authorization: Bearer ...`; lease tokens are returned only over the authenticated claim response and are never logged.

- `POST /v1/worker/claim` JSON `{"worker_id":"...","formats":[...]}` atomically claims one queued job. Response includes `job_id`, `format`, expiring `lease_token`, `attempt`, and an authenticated relative `source.url` with original upload SHA256/size. No work returns `204`.
- `GET /v1/worker/jobs/{id}/source` with `X-Lease-Token` streams the upload with Range support.
- `POST /v1/worker/jobs/{id}/heartbeat` JSON `lease_token`, `progress` refreshes the lease.
- `POST /v1/worker/jobs/{id}/result` multipart `lease_token` and flat ZIP `bundle`. The server rejects traversal, symlinks, duplicate/colliding names, oversized archives, invalid v1 manifests, bad hashes, and undecodable media. It validates in a bounded subprocess, publishes all files atomically, then returns a ready job with `scene.is_mock=false`.
- `POST /v1/worker/jobs/{id}/fail` JSON `lease_token`, `error` marks the job failed. Expired or stale leases get `409` and are requeued on the next claim.

The ZIP is an internal handoff; the app still downloads ordinary manifest/media URLs. `sourceSHA256` is the hash of the worker's packaged normalized source; the original upload hash is retained in the server receipt. No GPU processing is claimed by this backend.

## API

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/health` | `{"status":"ok","mode":"mock"}` or external mode |
| GET | `/v1/meta` | Version/limits/`mock` flags |
| GET | `/v1/scenes` | Sample catalog plus one scene per ready job |
| GET | `/v1/feed` | Recommended scenes from everyone (`limit`, `cursor`) |
| GET | `/v1/me/scenes?owner=` | Ready scenes uploaded by one owner |
| GET | `/v1/scenes/{id}` | One scene by its id |
| GET | `/v1/profiles/available?tag=` | Whether a tag can still be claimed |
| POST | `/v1/profiles` | Claim a unique tag with a display name |
| GET | `/v1/profiles/{tag}` | One traveler profile |
| POST | `/v1/shares` | Publish a ready clip at a short link |
| GET | `/v1/shares/{code}` | The share for a code (JSON) |
| DELETE | `/v1/shares/{code}` | Revoke a share link |
| POST | `/v1/jobs` | Multipart upload, returns a job |
| GET | `/v1/jobs/{id}` | Job status, progress, scene, error |
| POST | `/v1/jobs/{id}/cancel` | Cancel a queued/processing job (idempotent) |
| DELETE | `/v1/jobs/{id}?owner=` | Remove the owner's clip to the trash (idempotent) |
| GET | `/v1/me/trash?owner=` | The owner's removed clips and their restore deadlines |
| POST | `/v1/jobs/{id}/restore?owner=` | Restore a removed clip (idempotent) |
| GET/HEAD | `/media/{format}/{sample}/{file}` | Sample media with Range support |
| GET | `/` | Landing page from `www/` |
| GET | `/{code}` | Open Graph page for a share, or JSON with `Accept: application/json` |
| GET | `/assets/{file}` | Landing assets (CSS, icon) |

`POST /v1/jobs` multipart fields:

- `video` (required) file
- `city` optional string
- `captured_at` optional ISO8601 (normalized to UTC)
- `client_id` optional UUID; replaying it returns the existing job (`200`
  instead of `201`), and reusing it with a different `format` returns `409`
- `owner` optional public handle (letters, digits, `- _ . @`, spaces; max 128).
  Defaults to `client_id`, and is what `/v1/feed` and `/v1/me/scenes` group by
- `format` `splat-video-v1` (default) or `depth-video-v1`

Job: `{id, status: queued|processing|ready|failed|cancelled, progress: 0..1, scene|null, error|null}`.
A ready job always carries a scene: one whose scene cannot be resolved is reported as
`failed` with an error instead of a dead-end `ready`. `POST /v1/jobs/{id}/cancel`
stops a queued or processing job, releases any worker lease (its next heartbeat or
result gets `409`), keeps the upload, and answers `409` for an already finished job.
In mock mode, jobs get a `scene` after the simulated delay (`NOWAY_PROCESSING_SECONDS`,
default 3). In external mode, only a fully validated worker bundle becomes ready.

Scene: `{id, city, caption, first_frame_description, captured_at, is_mock, format,
manifest_url, source_url, cover_url, owner}`. `first_frame_description` is the
text description of the clip's first frame (contract v2 only; v1 omits it).
Media URLs are relative (`/media/...` samples, `/results/...` worker output).

Feed: `{scenes, next_cursor}`. The demo catalog leads the first page; every
uploaded scene follows, newest first. Pass `next_cursor` back as `cursor` until
it is `null`. `limit` is 1..100 (default 20).

Share: `POST /v1/shares` takes multipart `job_id` (required), `city` and
`caption` (both optional overrides). It answers
`{code, url, scene, created_at, expires_at}` with a short link like
`https://noway.video/2OXBi9kP5`. Only ready clips can be shared (`409`
otherwise, `404` for unknown jobs), re-sharing a job keeps its code, and a
revoked code returns `404`. The code is 8 characters without look-alikes
(`0O1lI`). `/{code}` renders per-clip Open Graph tags (title, image, video,
`noway://share/{code}`) for messengers; the page template lives in `www/`.

Profile: tags are lowercase ASCII letters, digits, `.` and `_`, 2–20
characters, and unique across the server (`POST /v1/profiles` answers `409`
when taken). Demo traveler handles and system names (`noway`, `admin`, …) are
reserved. The body is `{"tag": "max.travels", "name": "Max"}`; names are
trimmed to 1–40 characters.

Errors use `{"error": "...", "status": n}`. Invalid uploads are `400`, oversized
uploads `413`, format/idempotency conflicts `409`/`422`, too many active jobs
`429`, unknown jobs/media `404`.

## Contract versions

The app on a user's iPhone and this backend deploy independently, so the backend
may already be new while the installed app is old (or the reverse). App-facing
JSON requests carry the contract version they speak:

```
X-Noway-Contract-Version: 2
```

- No header means v1, the contract of every build made before versioning.
- The server serves that version or the newest supported one below it, and
  always echoes the served version in the same response header.
- A request above the latest known version is served the latest; a version that
  has been retired answers `410` with `supported_versions` and
  `latest_contract_version`, and the app should show "update".
- A malformed value (non-integer or below 1) answers `400`.

`SUPPORTED_VERSIONS` in `app/contract.py` is the list of renderable versions,
oldest first. v1 is frozen: every response field is either part of v1 or
explicitly gated in `app/contract.py`, so an old client never receives a field
it cannot decode. v2 adds a `contract_version` field (and `contract` in
`/v1/meta`) without renaming or removing anything. Media manifests keep their
own `version` field: the contract version is the JSON envelope, not the media
asset version.

`/health`, `/media`, `/results`, `/assets`, `/admin`, `/` and the worker API are
not versioned: they are binary, HTML or rolled out together with the backend.

## Sample media

`media/<format>/<sample>/` contains symlinks to the app's fixtures:

- `media/splat-video-v1/4` -> `swift/App/SplatVideosSample/4` (`sequence.json`,
  `source.mp4`, 20 `frame_*.splat`)
- `media/depth-video-v1/1` -> `swift/App/DepthTracks/1`
- `media/depth-video-v1/2` -> `swift/App/DepthTracks/2`

The manifests are served byte-identical to those files. If the fixtures move,
update the symlinks. Mock jobs rotate through the samples of their format.

Only files directly inside a sample directory are served; path traversal
(`..`, encoded slashes, dotfiles) returns `404`. Uploaded clips live under
`state/uploads/`; external workers can access only their currently leased upload.

## Persistence and limits

Jobs and upload metadata are stored in SQLite (`state/noway.sqlite3`) and
survive restarts; processing resumes after startup. Finished jobs and their
uploads are pruned after `NOWAY_JOB_RETENTION_DAYS`.

## Archiving clips

The app archives a clip from its gallery with `DELETE /v1/jobs/{id}?owner=`.
`owner` must be the uploader (the same handle `/v1/me/scenes` groups by), so an
archive only ever affects the caller's own clip. An archived clip is hidden at
once from every listing, job lookup, share page and the worker queue; a running
job is stopped like a cancel. Its upload, result files and shares are kept, so
`POST /v1/jobs/{id}/restore?owner=` puts it back unchanged (a live share link
works again too). `GET /v1/me/trash?owner=` lists what is archived, for the
app's "Archived videos" settings sheet.

An archive does not expire. It stays until its account is deleted, which
removes the account's archived clips with it; the app only offers permanent
deletion through account removal. The wire fields keep their old names
(`deleted_at`, `restore_deadline`, `days_left`): an archive reports a
far-future deadline so installed builds that still show a countdown keep
decoding it. `NOWAY_TRASH_RETENTION_DAYS` is legacy and only bounds the purge of
archives written by older backends that carried a real 30-day deadline.

| Variable | Default |
| --- | --- |
| `NOWAY_STATE_DIR` | `backend/state` |
| `NOWAY_DB_PATH` | `$NOWAY_STATE_DIR/noway.sqlite3` |
| `NOWAY_UPLOAD_DIR` | `$NOWAY_STATE_DIR/uploads` |
| `NOWAY_MEDIA_ROOT` | `backend/media` |
| `NOWAY_MAX_UPLOAD_BYTES` | `536870912` (512 MiB) |
| `NOWAY_PROCESSING_SECONDS` | `3` |
| `NOWAY_PROCESSING_MODE` | `mock` (`external` requires >=32-character token) |
| `NOWAY_WORKER_TOKEN` | empty (Bearer secret, never logged) |
| `NOWAY_ADMIN_TOKEN` | empty (enables the read-only SQLAdmin console at `/admin`) |
| `NOWAY_LEASE_SECONDS` | `900` seconds |
| `NOWAY_MAX_RESULT_BYTES` | `2147483648` compressed and expanded bytes |
| `NOWAY_VALIDATION_TIMEOUT` | `120` seconds wall/CPU timeout |
| `NOWAY_MAX_RESULT_FILES` | `10000` |
| `NOWAY_CORS_ORIGINS` | `http://127.0.0.1:8766,http://localhost:8766` |
| `NOWAY_JOB_RETENTION_DAYS` | `7` (`0` disables pruning) |
| `NOWAY_TRASH_RETENTION_DAYS` | `30` (legacy; an archive no longer expires) |
| `NOWAY_MAX_JOBS` | `200` active jobs |
| `NOWAY_SHARE_BASE_URL` | `https://noway.video` |
| `NOWAY_WEB_ROOT` | `../www` (landing and share templates) |

## Admin console

Setting `NOWAY_ADMIN_TOKEN` mounts a read-only SQLAdmin console at `/admin`
(log in as `admin`, password = that token). It opens the same SQLite file
through a separate SQLAlchemy engine and never writes, so it cannot disturb
the service's lease or idempotency transactions.

The console is a database browser: every persisted table has its own
read-only section (list, details, search, CSV/JSON export) under **Database**:
`jobs`, `uploads`, `worker_leases`, `worker_results`, `shares`, `profiles`.
Under **Processing** the **Colab runners** page
lists the current `worker_leases` rows joined with their jobs: runner id, job,
job status, pipeline/format, progress, attempt, lease state (`live`/`expired`)
with its UTC expiry, and the owning client. `?worker=<id>` filters to one
runner. A lease is live while `expires_at` is in the future, matching the
backend's own lease check.

## Layout

```
backend/
  app/
    main.py      # app factory, lifespan, simulator loop
    api.py       # routes
    admin.py     # read-only SQLAdmin console (Colab runners page)
    service.py   # job lifecycle, idempotency, scenes, rotation, cleanup
    samples.py   # sample discovery + manifest validation
    media.py     # safe path resolution, Range responses
    db.py        # SQLite schema/transactions
    models.py    # response models
    config.py    # Settings + env
  media/         # symlinks to sample fixtures
  state/         # runtime data (gitignored)
```

## Worker validation and deployment notes

Worker requests require TLS on a reachable production origin. No tunnel, GPU runtime,
model download or persistent Colab daemon is started by this server. The interactive
worker may claim one job or a bounded batch and heartbeat only while processing.
Never send Bearer/lease credentials to an origin from an untrusted source URL.

`result.json` (optional worker provenance) is preserved byte-for-byte; the server's
reserved `receipt.json` records its hash, original upload hash, packaged source hash,
validation report and artifact hashes. A decoded-media pass checks structure and
numeric stream properties; it does not prove inference ran or certify visual quality.

The mandatory `backend/validation/validate.py` subprocess requires ffmpeg/ffprobe on
PATH and the repository converter validation module. Failures close the publication
gate. It runs outside the event loop, with at most two validations, a process-group
wall timeout, CPU/file/descriptor limits and a Linux data memory limit. macOS rejects
that data limit, so actual metadata geometry/duration/frame ceilings and timeout
provide its bound; this is not a memory-hard sandbox. Result preflight ceilings are
8192 pixels per dimension, 240 fps, 600 seconds and 144000 declared frames.

Upload bodies are spooled by the ASGI multipart parser before per-file limits are
checked; deploy behind an ingress with an explicit request-body/disk quota. Only
trusted authenticated workers should reach result upload. Source uploads remain
private; published result files and receipts are public, so workers must keep
credentials and private paths out of their provenance files.

Run `backend/.venv/bin/python -m pytest backend/tests -q` from the repository root.
Lifecycle tests use explicitly patched synthetic bytes; real media gate rejection
and successful existing-package validation are separate from GPU evidence.

## Pipeline profiles

`POST /v1/jobs` accepts optional multipart `pipeline`. Allowlist (confirmed by
model registry): `vda-depth-v1` → VDA Small (depth default), `dav2-depth-v1` →
DAV2 Small (depth option), `sharp-splat-v1` → Apple SHARP (splat research default).
SHARP is explicitly authorized for this research comparison and always carries
`research_only:true` in meta, claim, job and receipt. This is not a production
certification; deployment policy must separately permit its research license.
VDA depth does not imply SAM, MI-GAN, or recovered backgrounds. A pipeline ID
selects a method; actual model/version/checkpoint provenance remains worker-owned
`result.json`, preserved separately from the server receipt.

The app's existing format-only request retains its shape and selects the format
default. Replaying a `client_id` with another pipeline returns 409. Unknown IDs or
format/pipeline mismatches return 422. Existing jobs are backfilled to their format
default on SQLite migration; this routing metadata does not retroactively prove
which model produced old artifacts.

Worker claim accepts optional `pipelines:[...]`; only matching format/profile
jobs are leased. If omitted, only each requested format's default profile is
eligible. Workers should explicitly advertise implemented profiles, for example
`{"worker_id":"vda-one-shot","formats":["depth-video-v1"],"pipelines":["vda-depth-v1"]}`.
Claim response, job response and server receipt include `pipeline` and
`research_only`; `/v1/meta.pipelines` lists IDs, format, default and research scope.

### Admin account inventory

The authenticated Colab runners page shows account emails, assigned tiers, and
recorded session counts. Collect the server inventory separately from HTTP:

```bash
.venv/bin/python colab/import_accounts.py --host us2 \
  --output state/colab-accounts-v1.json --watch 60
```

The importer lists credential filenames in `/opt/colab-proxy/config/tokens`
without opening them, and reads only account IDs from the session registry.
Types come from `~/.config/colab/tiers.json` (override with `--tiers`), matching
the RouterPlus dashboard's manually assigned labels. They are not a freshly
verified Google subscription. Session counts describe the saved server registry,
not GPU utilization or NoWay processing capacity. Failed imports retain the
last snapshot; after three minutes the page hides current occupancy and marks
the data stale. The snapshot contains emails, uses mode 0600, and belongs in the
ignored state directory. Keep the collector running alongside the local preview.
