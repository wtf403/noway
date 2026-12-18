#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT HUP INT TERM
swiftc "$root/swift/Sources/ParallaxKit/Video/DepthTrack.swift" \
  "$root/swift/Sources/ParallaxKit/Video/SplatSequence.swift" \
  "$root/backend/contracts/compatibility.swift" -o "$scratch/compatibility"
"$scratch/compatibility" "$root" "$@"
