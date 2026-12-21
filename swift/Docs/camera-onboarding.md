# Camera onboarding

## Ongoing goal

Never Stop improving and validating the Noway onboarding until Max explicitly says to stop. Revise this goal and the plan when requirements or evidence change, and delegate scoped work to sub-agents when useful. Preserve unrelated edits and work on the existing `main` branch. After delivery, concentrate follow-ups on unresolved validation and user feedback rather than needless edits.

Hourly local follow-up: `9c819719-c102-4099-b698-00f669714538`, attached to this thread. Requires this local device/app to be available.

## Current walkthrough

Use existing app screens with floating, touch-through guidance. Dim the surrounding UI with a clear cutout at the live control. Point to it with a white looping arrow outlined in black. Place the short instruction at the tail of the arrow. Keep checkpoints internal and show no step numbers, progress bar, onboarding label or cards. No Skip, Start or Continue buttons. Keep normal navigation and resume checkpoints.

1. Home highlights Camera in the dock.
2. Camera uses the single hint “Hold to record.” Circular controls use circular cutouts, draft buttons use capsule cutouts, and result cards retain rounded corners. Camera includes the 360° preview, shutter, recording, review, retake and save. Keep Camera as one internal checkpoint without displaying progress. Enable recording when the scene and recorder are ready. Physical camera and microphone stay off. Use the selected bundled DeoVR ikuce5 video from 15 seconds with 180° initial yaw. See onboarding-scene-source.md.
3. Place highlights Send when available. A matching clip and a nonempty job ID from successful submission finish onboarding immediately. Keep placement on failure. Migrate previously submitted processing checkpoints to completed. Background processing and private library installation continue independently. A five-second finishing hint dims around the center processing header with two animated underlines and an arrow. When the matching owned result is installed, an eight-second arrow points to its card. Hints pause behind sheets and close on the corresponding action. They never reactivate onboarding.

Replay is in Developer settings behind a triple tap on Preferences. Do not use iPhone Use. Preserve unrelated changes and use serialized local build-generic checks.

## Validation

Run from swift/

```sh
swiftc -parse-as-library Sources/ParallaxApp/Onboarding/NowayOnboardingStore.swift Tools/check-onboarding-state.swift -o /tmp/check-tour && /tmp/check-tour
swiftc -swift-version 6 Sources/ParallaxApp/Onboarding/NowayPanoramaExport.swift Tools/check-panorama-export.swift -o /tmp/check-panorama
/tmp/check-panorama App/Onboarding/deovr-ikuce5-first-60s.mp4 /tmp
IPHONE_CHAT_SLUG=camera-onboarding Scripts/iphone-build.sh build-generic
```

State tests passed for progress, resume, migration, duplicate and mismatched events, invalid job IDs, immediate completion and replay.

The recorder tracks AVPlayer time and exports the selected original HEVC samples with AVAssetExportPresetPassthrough after release. It copies only the video track, including across the loop at 15 seconds. The full sphere is preserved, independent of phone direction. The preview uses the initial 180° yaw. The recorder does not bake yaw into the source pixels.

Local five-second exports from 16.2 and 58 seconds both preserved 7680×3840, HEVC and limited-range BT.709 tags. The first frame of the ordinary take and a frame after the loop decoded identically to the source frames. Passthrough retains extra compressed samples around cuts for decoding, so the files can be larger than the displayed duration suggests. Device visuals and frame rate, spherical metadata, upload and eventual library installation remain unverified.
