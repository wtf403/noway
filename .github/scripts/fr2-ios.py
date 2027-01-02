#!/usr/bin/env python3
"""Owner-dispatched FR2 qualification. Nothing here provisions an Apple SDK or runtime."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2] / "swift"
CATALOG = ROOT / "App/Assets.xcassets"
ONBOARD = "deovr-ikuce5-first-60s.mp4"
VIDEO_SHA = "3c7c878faef1cfba6154ce3437dea0c4dbfe84e842e7d48af387c43ae10189ee"


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def source():
    proj = ROOT / "Parallax.xcodeproj"
    pbx = (proj / "project.pbxproj").read_text()
    scheme = ET.parse(proj / "xcshareddata/xcschemes/Parallax.xcscheme")
    require(any(n.get("BuildableName") == "Parallax.app" for n in scheme.iter("BuildableReference")), "Parallax scheme missing")
    for marker in ["com.wtf403.noway;", "com.wtf403.noway.widget;", "ParallaxWidget.appex in Embed", "ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon", "XCLocalSwiftPackageReference", "ParallaxKit"]:
        require(marker in pbx, f"Project no longer contains {marker}; review this job.")
    manifest = (ROOT / "Package.swift").read_text()
    require('name: "ParallaxKit"' in manifest, "Missing local ParallaxKit package")
    spec = (ROOT / "project.yml").read_text()
    missing = [s for s in re.findall(r"^\s*- path: (.+)$", spec, re.M) if not (ROOT / s).exists()]
    require(not (set(missing) - {"App/Onboarding"}), f"Missing project resources: {missing}")
    icons = CATALOG / "AppIcon.appiconset"
    items = json.loads((icons / "Contents.json").read_text())["images"]
    variants = {}
    for item in items:
        p = icons / item["filename"]
        require(p.parent == icons and p.is_file(), "Missing or unexpected icon path")
        with p.open("rb") as f:
            head = f.read(24)
        require(head[:8] == b"\x89PNG\r\n\x1a\n" and head[12:16] == b"IHDR", f"Not PNG: {p.name}")
        require(struct.unpack(">II", head[16:24]) == (1024, 1024), f"Not 1024 x 1024: {p.name}")
        variants["dark" if {"appearance":"luminosity","value":"dark"} in item.get("appearances", []) else "default"] = digest(p)
    require(set(variants) == {"default", "dark"} and len(set(variants.values())) == 2, "Two distinct app icon appearances required")
    print(f"Source: Parallax app, ParallaxWidget extension, local ParallaxKit; icon PNG SHA256: {json.dumps(variants, sort_keys=True)}")
    if "App/Onboarding" in missing:
        print("Intentionally untracked onboarding video absent from checkout; full build needs the separately provisioned input.")
    print(f"Host: {platform.system()} {platform.machine()}, logical CPUs visible: {len(os.sched_getaffinity(0)) if hasattr(os,'sched_getaffinity') else os.cpu_count()}")
    quota = Path("/sys/fs/cgroup/cpu.max")
    if quota.is_file():
        print(f"Worker cgroup quota/period (microseconds): {quota.read_text().strip()}")


def check_catalog(path):
    with path.open("rb") as f:
        require(f.read(8) == b"BOMStore", f"Not a compiled asset catalog: {path.name}")
    print(f"Compiled {path.name}: {path.stat().st_size} bytes, SHA256 {digest(path)}")


def icon_job(tmp):
    tool = Path("/opt/noway-tools/actool")
    require(tool.is_file() and os.access(tool, os.X_OK), "Provision the pinned standalone AssetKit actool at /opt/noway-tools/actool.")
    out = tmp / "icons"
    out.mkdir()
    subprocess.run([tool, CATALOG, "--compile", out, "--app-icon", "AppIcon", "--platform", "iphonesimulator",
                    "--target-device", "iphone", "--minimum-deployment-target", "26.0",
                    "--output-partial-info-plist", out / "partial.plist"], check=True)
    check_catalog(out / "Assets.car")
    with (out / "partial.plist").open("rb") as f:
        icons = plistlib.load(f)["CFBundleIcons"]["CFBundlePrimaryIcon"]
    require(icons.get("CFBundleIconName") == "AppIcon", "Compiler output lost AppIcon")
    print("Compiled Noway's actual icon catalog. No iOS app built or launched.")


def executable(bundle, identity):
    with (bundle / "Info.plist").open("rb") as f:
        meta = plistlib.load(f)
    require(meta.get("CFBundleIdentifier") == identity, f"Wrong bundle: {bundle.name}")
    name = meta["CFBundleExecutable"]
    require(name and name == Path(name).name, "Invalid binary name")
    with (bundle / name).open("rb") as f:
        header = f.read(32)
        require(len(header) == 32 and struct.unpack_from("<II", header) == (0xfeedfacf, 0x0100000c), "Expected an arm64 Mach-O executable")
        ncmds, size = struct.unpack_from("<II", header, 16)
        require(0 < size < 8 * 1024 * 1024 and ncmds <= size // 8, "Unexpected Mach-O command list")
        cmds = f.read(size)
    i = 0
    for _ in range(ncmds):
        require(i + 8 <= len(cmds), "Truncated Mach-O command list")
        cmd, step = struct.unpack_from("<II", cmds, i)
        require(8 <= step <= len(cmds) - i, "Malformed Mach-O command")
        if cmd == 0x32 and step >= 24 and struct.unpack_from("<I", cmds, i+8)[0] == 7:
            return  # LC_BUILD_VERSION: PLATFORM_IOSSIMULATOR, not a Linux/device executable
        i += step
    raise SystemExit(f"Bundle {identity} is not an iOS Simulator build")


def simulator_job(tmp):
    require(os.environ.get("NOWAY_FR2_IOS_SDK_ALLOWED") == "true", "No approved provisioned Apple SDK for this runner.")
    require(shutil.which("x86sim"), "x86sim is not installed")
    status = json.loads(subprocess.check_output(["x86sim", "dev", "status", "--json"], text=True))
    require(status.get("ready_sim") and any(p["id"] == "swiftbuild" and p["state"] == "ok" for p in status["pieces"]), "Provisioned simulator SDK/toolchain + Swift Build not ready")
    own_asset = Path("/opt/noway-inputs") / ONBOARD
    require(own_asset.is_file() and digest(own_asset) == VIDEO_SHA, "Provide the authorized onboarding video with its documented checksum in /opt/noway-inputs.")
    # Use the shared scheme in the tracked .xcodeproj; omit the XcodeGen manifest in this disposable copy only.
    project = tmp / "Parallax"
    shutil.copytree(ROOT, project, ignore=shutil.ignore_patterns("project.yml", ".build", "DerivedData"))
    media = project / "App/Onboarding"
    media.mkdir(exist_ok=True)
    shutil.copyfile(own_asset, media / ONBOARD)
    log = tmp / "build.log"
    env = dict(os.environ, XCODE_SCHEME="Parallax")
    command = ["x86sim", "dev", "build", str(project), "CODE_SIGNING_ALLOWED=NO"]
    with log.open("w") as out:
        proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env)
        for line in proc.stdout:
            print(line, end="", flush=True)
            out.write(line)
        require(proc.wait() == 0, "x86sim failed to build Parallax")
    app = Path(log.read_text().strip().splitlines()[-1].strip())
    require(app.name == "Parallax.app" and app.is_dir(), "No built simulator app at x86sim's reported path")
    executable(app, "com.wtf403.noway")
    executable(app / "PlugIns/ParallaxWidget.appex", "com.wtf403.noway.widget")
    check_catalog(app / "Assets.car")
    print("Verified arm64 iOS Simulator Mach-O app and embedded widget. Not a signed device build or a runtime test.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=["preflight", "icons", "simulator"])
    mode = parser.parse_args().mode
    source()
    if mode == "preflight":
        print("Preflight passed; no compilation or runtime test was requested.")
    else:
        with tempfile.TemporaryDirectory(dir=os.environ.get("RUNNER_TEMP")) as stage:
            (icon_job if mode == "icons" else simulator_job)(Path(stage))
