#!/bin/bash
# Export an existing Parallax .xcarchive to an IPA and upload it to TestFlight
# (App Store Connect), then validate before uploading.
#
#   Scripts/testflight-upload.sh [path/to/Parallax.xcarchive]
#
# This script does NOT create the archive. Scripts/iphone-build.sh is the only
# sanctioned xcodebuild entry point, and it supports build, build-generic,
# install, settings, status and wait -- there is no archive action, so there is
# no wrapper path for archiving. The IPA is produced from an archive that
# already exists.
#
# The IPA export step (`xcodebuild -exportArchive`) is only run when no IPA is
# already present and ALLOW_DIRECT_XCODEBUILD=1 is set, i.e. after the user has
# agreed to bypass the wrapper. It never archives.
#
# Authentication (one of):
#   API key:     ASC_API_KEY_ID, ASC_API_ISSUER_ID, optional ASC_API_KEY_PATH
#   Apple ID:    ASC_APPLE_ID and ASC_APP_PASSWORD (app-specific password, read
#                through -p @env:ASC_APP_PASSWORD so it is never printed)
#
# Other options:
#   IPA=<path>            upload an existing IPA instead of exporting one
#   SKIP_VALIDATE=1       skip the --validate-app step
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXPORT_OPTIONS="$ROOT/ExportOptions.plist"
OUT_DIR="${OUT_DIR:-$ROOT/build/testflight}"
EXPORT_DIR="$OUT_DIR/export"

die() { echo "error: $*" >&2; exit 1; }

ARCHIVE="${1:-}"
if [ -z "$ARCHIVE" ]; then
  ARCHIVE="$(find "$OUT_DIR" "$ROOT/build" -name '*.xcarchive' -maxdepth 4 -type d 2>/dev/null \
    | xargs -I{} stat -f '%m %N' {} 2>/dev/null | sort -n | tail -n 1 | cut -d' ' -f2-)"
fi
[ -n "${ARCHIVE:-}" ] || die "no .xcarchive found; pass one as the first argument"
[ -d "$ARCHIVE" ] || die "archive not found: $ARCHIVE"
[ -f "$EXPORT_OPTIONS" ] || die "missing export options: $EXPORT_OPTIONS"

mkdir -p "$OUT_DIR"
chmod 700 "$OUT_DIR"

IPA="${IPA:-}"
if [ -z "$IPA" ]; then
  IPA="$(find "$EXPORT_DIR" -maxdepth 2 -name '*.ipa' 2>/dev/null | head -n 1)"
fi

if [ -z "$IPA" ]; then
  if [ "${ALLOW_DIRECT_XCODEBUILD:-0}" != "1" ]; then
    cat >&2 <<EOF
No IPA found under $EXPORT_DIR.
Exporting an IPA requires \`xcodebuild -exportArchive\`, and there is no wrapper
command for it in Scripts/iphone-build.sh. Confirm with the user first, then
re-run with ALLOW_DIRECT_XCODEBUILD=1 (this never archives, only exports).
EOF
    exit 2
  fi
  echo "exporting IPA from $ARCHIVE (direct xcodebuild -exportArchive)..."
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportPath "$EXPORT_DIR" \
    -exportOptionsPlist "$EXPORT_OPTIONS" \
    -allowProvisioningUpdates
  IPA="$(find "$EXPORT_DIR" -maxdepth 2 -name '*.ipa' | head -n 1)"
fi
[ -n "$IPA" ] && [ -f "$IPA" ] || die "IPA not found after export"
echo "IPA: $IPA"

AUTH_ARGS=()
if [ -n "${ASC_API_KEY_ID:-}" ] && [ -n "${ASC_API_ISSUER_ID:-}" ]; then
  AUTH_ARGS=(--api-key "$ASC_API_KEY_ID" --api-issuer "$ASC_API_ISSUER_ID")
  if [ -n "${ASC_API_KEY_PATH:-}" ]; then
    [ -f "$ASC_API_KEY_PATH" ] || die "API key file not found: $ASC_API_KEY_PATH"
    AUTH_ARGS+=(--p8-file-path "$ASC_API_KEY_PATH")
  fi
elif [ -n "${ASC_APPLE_ID:-}" ] && [ -n "${ASC_APP_PASSWORD:-}" ]; then
  AUTH_ARGS=(-u "$ASC_APPLE_ID" -p "@env:ASC_APP_PASSWORD")
else
  die "set ASC_API_KEY_ID+ASC_API_ISSUER_ID (API key) or ASC_APPLE_ID+ASC_APP_PASSWORD (Apple ID)"
fi

if [ "${SKIP_VALIDATE:-0}" != "1" ]; then
  echo "validating $IPA ..."
  xcrun altool --validate-app -f "$IPA" --type ios "${AUTH_ARGS[@]}"
fi

echo "uploading $IPA to App Store Connect ..."
xcrun altool --upload-app -f "$IPA" --type ios "${AUTH_ARGS[@]}"
echo "upload accepted; check TestFlight processing status in App Store Connect"
