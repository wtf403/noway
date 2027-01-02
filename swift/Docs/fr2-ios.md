# Qualify Noway on an FR2 Linux runner

This manual workflow is separate from build distribution. It never signs, publishes, uploads build products or downloads Apple components. Source work targets **Parallax** (Noway), iOS **26.0**, with a local Swift 6 **ParallaxKit** package and an embedded **ParallaxWidget**. The app compiles some Metal shaders at runtime; a successful compile cannot establish working GPU rendering.

## Dispatch

Run **Noway iOS on FR2 (manual)** in this original repository for a reviewed commit on main. Copy the full commit SHA into the required input. A hosted gate checks this SHA, owner, mode and a fresh random one-job runner label before the FR2 job can be queued. Dispatches from other refs, repos or accounts are skipped. Runs are serialized. A skipped job is not a pass. Dispatch first; only start the matching ephemeral runner once the gate succeeds and `qualify` is queued.

```sh
sha=$(gh api repos/wtf403/noway/commits/main --jq .sha)
label="fr2-noway-$(openssl rand -hex 16)"
gh workflow run fr2-ios.yml --repo wtf403/noway --ref main \
  -f mode=preflight -f reviewed_sha="$sha" -f runner_label="$label"
```

The operator must review the SHA before dispatch. GitHub only exposes a new workflow for manual dispatch once its definition is on the default branch.

* **preflight:** Standard Python 3 + Git on Linux x86_64. Verifies the checked-out SHA, shared app scheme, widget embedding, package and catalog configuration, plus 1024×1024 headers/hashes of both icon appearances. Reports CPU visibility/cgroup quota. No Xcode, x86Sim, Apple SDK or signing identity. No one should read a passing preflight as an app build.
* **icons:** Runs the standalone open-source Linux `actool` from x86Sim, against Noway's actual icon catalog. Verifies the generated `Assets.car` signature, SHA-256, byte count and primary-icon entry in the emitted partial Info.plist. It compiles the assets, not the product. The asset catalog and its two PNGs are committed; the SDK and full Xcode are not required for this step.
* **release-qualification:** Qualifies the x86Sim 0.24.2-pinned Linux-only tools in its own immutable local runner image (Swift 6.4.4, patched frontend, Sweetpad 0.1.29, xtool `7a243e2f7`, rcodesign 0.29.0, ipsw 3.1.743). Compiles and executes a standalone Swift program, then compiles the real Noway icon catalog. The presence of signing utilities is a version check only: no Apple sign-in, device login, signing, iOS SDK compile, or upload. It is not a built or signed archive.
* **simulator:** The hosted gate currently refuses this mode before creating a FR2 runner job. A future reviewed simulator image requires an owner-provisioned suitable Apple SDK, x86Sim and Swift Build, plus the authorized private resource listed below. No automatic provisioning. A separately approved workflow must keep the script’s `NOWAY_FR2_IOS_SDK_ALLOWED` gate fail-closed. In a disposable copy, build the tracked shared Xcode project with `XCODE_SCHEME=Parallax x86sim dev build DIR CODE_SIGNING_ALLOWED=NO`. This intentionally skips regeneration from the separate XcodeGen definition. Check the linked app **and** embedded widget for an arm64 iOS Simulator load command, both bundle IDs and a compiled asset catalog. No signing for real devices, upload, App Store gate, or launch is asserted. For a runtime check on a separately provisioned, owner-approved simulator, use the [upstream documented run/test path](https://github.com/x86sim/x86sim/blob/5d79cf732f07b06f44eb8f69ca46d499fe232e7c/docs/reference/BUILDING-APPS.md). Report sustained launch and verify the actual feature (including Metal where required); a returned PID alone is not acceptance.

## Verified results (January 2, 2027)

| Qualification | Reviewed source | Actual GitHub Actions result |
| --- | --- | --- |
| FR2 Linux runner and source preflight | `f3a21308039896891754d03383d164ca8156b543` | [Run 53250637064](https://github.com/wtf403/noway/actions/runs/53250637064) succeeded |
| FR2 Linux icon compilation | `fd71cd8a728bb373fe1db5b78146476d74d99adc` | [Run 53251285169](https://github.com/wtf403/noway/actions/runs/53251285169) succeeded |
| FR2 Linux icon repeat qualification | `6ccf27e2c3663d52540b70341cd7e8b1ed7b5971` | [Run 53262640208](https://github.com/wtf403/noway/actions/runs/53262640208) succeeded |

These jobs used runner 2.339.1 and rootless disposable Podman containers, registered with one custom label for one job. FR2 reported 18 visible logical CPUs; the preflight container was capped at 4 vCPUs / 8 GiB, and the icon worker at 6 vCPUs / 16 GiB. GitHub completed these jobs successfully and the ephemeral registrations were removed.

The Linux icon job used Swift **6.3.3**, the pinned standalone AssetKit `actool`, and the two real Noway 1024-pixel icon PNGs. The compiled `Assets.car` measured **52,295 bytes**, SHA-256 `1201127b63d96cbaae45867b9a5d3b2af1d8e0a9533db21d624b89d1841033e7`. The output had the expected BOMStore signature and primary icon `AppIcon` in the generated plist. This is a genuine asset catalog produced on Linux, not a copied Mac output. The independently compiled Xcode 26.6 reference catalog is 52,504 bytes; byte-identical output is not assumed.

An unsigned arm64 iOS Simulator build of `fd71cd8` also succeeded separately on a Mac using Xcode 26.6 / iOS Simulator SDK 26.5. Both the actual app and widget passed bundle and Mach-O platform checks. The patch preserves physical-device presentation callbacks; simulator builds use successful GPU command completion as a first-frame readiness approximation. No simulator launch, Metal rendering check, or **full iOS app build on FR2** is claimed. Apple SDK/runtime provisioning on FR2 remains unresolved.

## Build the runner images from source

The tested image recipes are under [`.github/fr2-runner`](../../.github/fr2-runner):

* [`Containerfile.runner`](../../.github/fr2-runner/Containerfile.runner): Ubuntu 24.04 image digest, official Linux x64 runner v2.339.1 with the release archive's SHA-256 verified before extraction, and Python 3/Git. Default user inside the image is unprivileged `ci`.
* [`Containerfile.actool`](../../.github/fr2-runner/Containerfile.actool): pinned Linux Swift image (Swift 6.3.3), the baseline runner copied from the preceding local tag, and the [pinned x86Sim actool package](https://github.com/x86sim/x86sim/tree/5d79cf732f07b06f44eb8f69ca46d499fe232e7c/tools/dev/actool) built from a detached commit with its locked SwiftPM dependencies. This is **not Apple's Xcode binary**. Use Swift 6.3, not 6.2: the pinned AssetKit dependency requires it. No Apple components are downloaded.

On FR2, prepare Podman with rootless networking and a dedicated system account with subuid/subgid allocation, its own container storage and systemd user session. Invoke the following as that dedicated account, never as the root Podman user. Use a reviewed source checkout and the minimal recipe-only build context below and do not give the build access to service data or credentials. Start in the repository root:

```sh
test "$(id -u)" != 0
podman info --format '{{.Host.Security.Rootless}}' | grep -Fx true
cd .github/fr2-runner
podman build --pull=missing -t localhost/noway-fr2-runner:2.339.1 -f Containerfile.runner .
podman build --pull=missing -t localhost/noway-fr2-runner:swift-actool -f Containerfile.actool .
podman image inspect localhost/noway-fr2-runner:2.339.1 localhost/noway-fr2-runner:swift-actool --format '{{.Os}}/{{.Architecture}} {{.User}} {{.ID}}'
podman run --rm --network=none localhost/noway-fr2-runner:swift-actool swift --version
```

The previous local image IDs were `cc9370ed432a9e815dd8015b1371ecf18e83f02d855aa200abb3256d0ae3413f` (baseline) and `552c31e7a35b564322f64d6bc8126cef0e7c7cc8e7fad851df0d1220c60407c2` (actool). They are references to the successful builds, not registry pull URLs or required byte-for-byte reproduction targets. The base image digests, runner archive hash, x86Sim commit and Swift dependency lock are pinned. Ubuntu apt packages follow the base distribution's repositories; reproducing an identical layer hash would additionally require immutable package snapshots. Rebuild and requalify after dependency updates; do not publish these images.

### OSS release-qualification runner

[Containerfile.oss](../../.github/fr2-runner/Containerfile.oss) layers the following verified public Linux binaries over the existing local icon worker:

- The official Linux Swift 6.4.4 release and pinned patched Swift frontend, from [x86Sim v0.24.2 pins](https://github.com/x86sim/x86sim/blob/v0.24.2/tools/dev/pins.toml).
- The public Sweetpad 0.1.29 release, pinned xtool fork at `7a243e2f7efceaa059b40f4e5eb4860e22d9215e` compiled with its locked SwiftPM dependencies, and its official libimobiledevice-family shared libraries (libimobiledevice 1.4.0, libplist 2.8.1, libtatsu 1.1.1, libimobiledevice-glue 1.3.3, libusbmuxd 2.1.1).
- Pinned rcodesign 0.29.0 and ipsw 3.1.743 release archives checked against the upstream SHA-256 values.

Provision these outside the active Apple session using an isolated, credential-free developer environment; build xtool and its open-source dependencies there. Assemble a minimal context containing only `Containerfile.oss` and the verified public bits in this layout:

```
toolchain/
  swift/                # extracted official Linux Swift toolchain
  frontend/             # verified x86Sim Swift frontend archive directory
  sweetpad/             # verified upstream Sweetpad package
  bin/                  # xtool.real, wrapper xtool, rcodesign, ipsw
  lib/                  # public libimobiledevice-family shared libraries only
```

The xtool wrapper uses `LD_LIBRARY_PATH=/opt/noway-toolchain/swift/usr/lib/swift/linux:/opt/noway-toolchain/lib` for its process only and execs `/opt/noway-toolchain/bin/xtool.real`. Keep the old standalone actool and its runtime intact. As the rootless runner account, from this staged directory:

```sh
podman build --network=none --pull=never -t localhost/noway-fr2-runner:x86sim-0.24.2-oss -f Containerfile.oss .
podman run --rm --network=none localhost/noway-fr2-runner:x86sim-0.24.2-oss swift --version
```

Never use a whole home directory, device profile, Apple session, token, simulator runtime, Apple SDK, signing key, provisioning profile or credential store as build context. The launcher selects this image for `release-qualification` only. Apple SDK and simulator readiness are separate and must not be inferred from these executable checks.

## Start a single isolated worker and dispatch

FR2 provides the root-owned launcher `/usr/local/sbin/noway-fr2-runner-start`, installed from [runner-start.sh](../../.github/fr2-runner/runner-start.sh) (0750); its [runner-entry.sh](../../.github/fr2-runner/runner-entry.sh) is installed at `/usr/local/lib/noway-ci/runner-entry.sh` (0755). The root-owned [runner-guard.sh](../../.github/fr2-runner/runner-guard.sh) is installed at `/usr/local/lib/noway-ci/runner-guard.sh` (0750) and adds a temporary `nftables` output denial scoped only to the dedicated runner socket UID (host/local destinations, private/reserved IPv4, and IPv6). The container uses public DNS so the guard can deny local DNS. No global firewall policy is changed. The launcher refuses a stale prior guard. It accepts a registration token over stdin and the chosen mode and fresh random label as nonsecret arguments, verifies FR2 and no active job/container, and starts the chosen image through the dedicated **rootless** Podman account. It supports `preflight`, `icons` and `release-qualification` only. The runner drops all Linux capabilities, forbids gaining privileges and host loopback access, has CPU/memory/PID/runtime limits, and registers its name and only custom label to the same fresh `fr2-noway-<32 hex>` value (`--ephemeral --no-default-labels --disableupdate`). It exits/removes itself after its one job. No host paths or container control socket are mounted. Never reuse labels or invoke multiple launches concurrently.

Do not replace this guard with a privileged runner. On a replacement host, recreate and audit the equivalent owner-protected launcher and rootless environment before accepting any jobs. The scoped guard supplements host-loopback denial; verify actual rootless-container egress to GitHub and denial of local/private/metadata paths before each qualification. This remains a public repository and not an unrestricted sandbox. No Apple runtime or private onboarding media belongs in these images.

From a trusted owner-authorized terminal with GitHub CLI access, after reviewing the source revision (the registration token is transient, piped directly to the host without printing, copying or persisting it in the repository):

```sh
set -euo pipefail
mode=icons  # or preflight / release-qualification
reviewed_sha=$(gh api repos/wtf403/noway/commits/main --jq .sha)
label="fr2-noway-$(openssl rand -hex 16)"
# Review the exact SHA, ensure no other FR2 job/registration is active.
gh workflow run fr2-ios.yml --repo wtf403/noway --ref main \
  -f mode="$mode" -f reviewed_sha="$reviewed_sha" -f runner_label="$label"
# Inspect this run. Only after gate succeeds and qualify is queued:
gh api -X POST repos/wtf403/noway/actions/runners/registration-token --jq .token \
  | ssh -T fr2 "sudo /usr/local/sbin/noway-fr2-runner-start $mode $label"
```

Never use shell tracing (`set -x`) for registration, pass registration tokens as a remote launcher argument or include them in logs. The launcher owns the mode-specific image selection; an icons job requires the icons worker. Confirm GitHub shows completion of the exact reviewed SHA and the intended mode, including the `qualify` job rather than a skipped job:

```sh
gh run list --repo wtf403/noway --workflow fr2-ios.yml --event workflow_dispatch -L 5
# Select the matching run shown above.
gh run view RUN_ID --repo wtf403/noway --json conclusion,status,headSha,jobs
gh run view RUN_ID --repo wtf403/noway --log
gh api repos/wtf403/noway/actions/runners --jq '[.runners[] | select(.name | startswith("fr2-noway-")) | {name,status,busy}]'
```

The last check should show no remaining FR2 runner after the ephemeral job. Once the job and container have exited, remove only the scoped egress guard with `ssh -T fr2 sudo /usr/local/lib/noway-ci/runner-guard.sh stop`; this refuses to run while a qualification unit/container is active. Investigate a timed-out/stranded worker and its registration before starting another job; do not silently replace it or use a stale registration token.

## Isolation and full-app inputs

This is a public repository. Actor and branch checks are guards on this workflow, **not** a security boundary for a machine. Use an ephemeral isolated runner (never a shared production shell), non-root, with no SSH agent, host filesystem mounts, SSH keys, Docker socket, recovery data, Drive authorization or cloud metadata access. Register the ephemeral runner with no default labels and the unique owner-issued label matching this run; the job also verifies its runner name, Linux x86_64 and non-root identity. This keeps generic Linux jobs from selecting this runner. Keep runner registration scoped and access restricted. Do not run this job from PRs or use long-lived signing/production secrets.

The XcodeGen definition and committed Xcode project reference `App/Onboarding`; its 286,362,719-byte video is intentionally gitignored. For an authorized simulator build only, provision the **existing** copy read-only at `/opt/noway-inputs/deovr-ikuce5-first-60s.mp4` inside the isolated job, matching the [documented SHA-256](onboarding-scene-source.md). Do not publish, re-download or substitute a dummy file. The build stages it privately in a temporary directory, removed after the job. Without that input or a ready SDK, the simulator job fails instead of producing an incomplete app. Keep those inputs unavailable to other jobs.

For signed archives or TestFlight, retain the separate Apple toolchain and signing flow; do not use the generated simulator binary. See [the existing iPhone build helper](../Scripts/iphone-build.sh).
