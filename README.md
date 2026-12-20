<p align="center">
  <img src="www/assets/noway-waymark.svg" width="64" height="64" alt="Noway waymark">
</p>

<h1 align="center">Noway</h1>

<p align="center">
  <strong>Take the place with you.</strong><br>
  Film a few seconds of a trip. Come back and look around.
</p>

<p align="center">
  <a href="https://noway.video">Website</a> ·
  <a href="#getting-started">Getting started</a> ·
  <a href="backend/README.md">API reference</a> ·
  <a href="#repository">Repository</a>
</p>

---

Noway is an iOS app for collecting short video memories and viewing them with
parallax. The project combines a SwiftUI app, Metal rendering, a FastAPI processing
service, and a website for sharing clips.

The app's Xcode project and core Swift package retain the **Parallax** name.
The current app lives in [`swift/`](swift/); [`parallax/`](parallax/) contains the
earlier prototype and its design notes.

## Experience

- **Capture and collect.** Record short clips or import videos into a memory gallery.
- **Look around.** Play prepared depth and splat scenes with viewpoint changes
  driven by supported head tracking or phone motion.
- **Keep a memory nearby.** A WidgetKit extension brings memories to the Home Screen.
- **Share a place.** The backend publishes ready clips through short links with
  per-clip Open Graph previews.

## How it works

```text
iOS app → upload → processing job → prepared scene → parallax playback
                         │
                         ├─ mock: bundled sample output
                         └─ external: authenticated worker + validated result
```

The backend stores job metadata in SQLite and serves scene manifests and media.
External workers claim jobs, report progress, and return validated result bundles.
The default local mode is **mock**: it simulates processing and returns a sample
scene. It does not convert the uploaded video.

Depth estimation and splat pipelines are experimental. Validated media packaging
does not establish reconstruction quality, recovered hidden surfaces, or device
performance. Pipeline profiles and research scope are documented in the
[backend guide](backend/README.md#pipeline-profiles).

## Getting started

### iOS app

Use macOS, Xcode with the iOS 26 SDK, and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
The app's deployment target is **iOS 26.0**.

```sh
cd swift
xcodegen generate
open Parallax.xcodeproj
```

Select the **Parallax** scheme, configure your signing team for the app and widget
targets, and run on an iPhone. Head tracking depends on device support and camera
permission. The generated project defaults to `https://noway.video`; configure
`NowayAPIBaseURL` in [`swift/project.yml`](swift/project.yml) before generating the
project to use another server. On a phone, a local server must be reachable over
your network.

### Local backend

From the repository root, with Python 3.11 or newer:

```sh
python3 -m venv backend/.venv
backend/.venv/bin/python -m pip install -r backend/requirements.txt
cd backend
.venv/bin/python -m app --host 0.0.0.0 --port 8000
```

Open `http://localhost:8000/health` to check the service, or
`http://localhost:8000/` for the website. Mock playback requires the sample media
described in the [sample-media guide](backend/README.md#sample-media); fixture
symlinks alone do not supply those assets in a fresh clone.

See the [backend guide](backend/README.md) for API contracts, environment variables,
worker setup, and validation requirements. External result validation also needs
FFmpeg and FFprobe on `PATH`.

## Repository

| Path | Contents |
| --- | --- |
| [`swift/`](swift/) | Current SwiftUI app, ParallaxKit library, Metal rendering, and memory widget |
| [`backend/`](backend/README.md) | FastAPI service, SQLite persistence, worker API, and tests |
| [`www/`](www/README.md) | Landing page, interactive web scenes, and share-page template |
| [`parallax/`](parallax/README.md) | Earlier player prototype, authoring tools, and architecture notes |
| [`docs/`](docs/) | Thesis materials, spatial-video plans, and format references |

## Backend checks

From the repository root, after installing backend dependencies:

```sh
backend/.venv/bin/python -m pip install pytest httpx
backend/.venv/bin/python -m pytest backend/tests -q
```

Backend tests exercise service behavior and validation. Playback quality, camera
tracking, gestures, and audio need separate checks on a physical device.
