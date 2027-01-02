# Qualify Noway on an FR2 Linux runner

This manual workflow is separate from build distribution. It never signs, publishes, uploads build products or downloads Apple components. Source work targets **Parallax** (Noway), iOS **26.0**, with a local Swift 6 **ParallaxKit** package and an embedded **ParallaxWidget**. The app compiles some Metal shaders at runtime; a successful compile cannot establish working GPU rendering.

## Dispatch

Run **Noway iOS on FR2 (manual)** for a reviewed commit on main. Copy the full commit SHA into the required input. Dispatches from other refs, repos or accounts are skipped. Runs are serialized. A successfully skipped job is not a pass. Example:

```sh
sha=$(gh api repos/wtf403/noway/commits/main --jq .sha)
gh workflow run fr2-ios.yml --repo wtf403/noway --ref main -f mode=preflight -f reviewed_sha="$sha"
```

The operator must review the SHA before dispatch. GitHub only exposes a new workflow for manual dispatch once its definition is on the default branch.

* **preflight:** Standard Python 3 + Git on Linux x86_64. Verifies the checked-out SHA, shared app scheme, widget embedding, package and catalog configuration, plus 1024×1024 headers/hashes of both icon appearances. Reports CPU visibility/cgroup quota. No Xcode, x86Sim, Apple SDK or signing identity. No one should read a passing preflight as an app build.
* **icons:** Runs the standalone open-source Linux `actool` from x86Sim, against Noway's actual icon catalog. Verifies the generated `Assets.car` signature, SHA-256, byte count and primary-icon entry in the emitted partial Info.plist. It compiles the assets, not the product. The asset catalog and its two PNGs are committed; the SDK and full Xcode are not required for this step.
* **simulator:** Requires an owner-provisioned suitable SDK, x86Sim and Swift Build, plus the authorized private resource listed below. No automatic provisioning. On a host on which the owner may use that Apple software, explicitly set the repository variable `NOWAY_FR2_IOS_SDK_ALLOWED=true`; otherwise leave it unset. In a disposable copy, build the tracked shared Xcode project with `XCODE_SCHEME=Parallax x86sim dev build DIR CODE_SIGNING_ALLOWED=NO`. This intentionally skips regeneration from the separate XcodeGen definition. Check the linked app **and** embedded widget for an arm64 iOS Simulator load command, both bundle IDs and a compiled asset catalog. No signing for real devices, upload, App Store gate, or launch is asserted. For a runtime check on a separately provisioned, owner-approved simulator, use the [upstream documented run/test path](https://github.com/x86sim/x86sim/blob/5d79cf732f07b06f44eb8f69ca46d499fe232e7c/docs/reference/BUILDING-APPS.md). Report sustained launch and verify the actual feature (including Metal where required); a returned PID alone is not acceptance.

## Provisioning the open-source icon compiler

Audit the upstream revision and its locked SwiftPM dependencies. In an isolated Linux Swift 6 builder with a compatible Swift toolchain:

```sh
git clone https://github.com/x86sim/x86sim.git
git -C x86sim checkout --detach 5d79cf732f07b06f44eb8f69ca46d499fe232e7c
pkg="$PWD/x86sim/tools/dev/actool"
swift build --package-path "$pkg" --force-resolved-versions -j 2 -c release --product actool
bin=$(swift build --package-path "$pkg" -c release --show-bin-path)
install -D -m 0755 "$bin/actool" /opt/noway-tools/actool
```

Provision in the runner image, not with elevated privileges in a workflow. Include required Linux runtime libraries from the same Swift build image. This is the [upstream actool package](https://github.com/x86sim/x86sim/tree/5d79cf732f07b06f44eb8f69ca46d499fe232e7c/tools/dev/actool), **not Apple's Xcode binary**. Do not fetch a simulator runtime to compile two PNGs.

## Isolation and full-app inputs

This is a public repository. Actor and branch checks are guards on this workflow, **not** a security boundary for a machine. Use an ephemeral isolated runner (never a shared production shell), non-root, with no SSH agent, host filesystem mounts, SSH keys, Docker socket, recovery data, Drive authorization or cloud metadata access. Register the ephemeral runner with `--no-default-labels --labels fr2-x86sim`; this job routes using only that exact label and then verifies Linux x86_64. This keeps generic Linux jobs from selecting this runner. Keep runner registration scoped and access restricted. Do not run this job from PRs or use long-lived signing/production secrets.

The XcodeGen definition and committed Xcode project reference `App/Onboarding`; its 286,362,719-byte video is intentionally gitignored. For an authorized simulator build only, provision the **existing** copy read-only at `/opt/noway-inputs/deovr-ikuce5-first-60s.mp4` inside the isolated job, matching the [documented SHA-256](onboarding-scene-source.md). Do not publish, re-download or substitute a dummy file. The build stages it privately in a temporary directory, removed after the job. Without that input or a ready SDK, the simulator job fails instead of producing an incomplete app. Keep those inputs unavailable to other jobs.

For signed archives or TestFlight, retain the separate Apple toolchain and signing flow; do not use the generated simulator binary. See [the existing iPhone build helper](../Scripts/iphone-build.sh).
