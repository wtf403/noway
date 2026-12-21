#!/bin/bash
# Serialized build/install/launch for the connected iPhone.
#
# Every chat must build through this script instead of calling xcodebuild or
# devicectl directly. It takes an exclusive fcntl lock, so parallel chats queue
# up and builds never run at the same time. The lock is held by the open file
# description, so it is released automatically even if a chat dies mid-build.
#
#   iphone-build.sh                    # build, install, launch (default)
#   iphone-build.sh build              # build only, prints the .app path
#   iphone-build.sh build-generic      # build/sign using existing profiles; no phone or install
#   iphone-build.sh archive [path]     # Release archive (default build/iphone-build/Parallax.xcarchive)
#   iphone-build.sh install <app>      # install and launch an existing .app
#   iphone-build.sh settings          # effective iOS build settings; no build/sign/install
#   iphone-build.sh status            # who holds the lock, last result
#   iphone-build.sh wait              # block until the lock is free
#
# Extra xcodebuild settings can be appended, e.g.:
#   iphone-build.sh build CONFIGURATION=Release
set -eo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE="$ROOT/build/iphone-build"
OUT="$STATE/DerivedData"
DEVICE_ID="${IPHONE_DEVICE_ID:-88C1D3F0-E61D-590F-B508-9BA90B8D3B13}"
SCHEME="${IPHONE_SCHEME:-Parallax}"
BUNDLE_ID="${IPHONE_BUNDLE_ID:-com.wtf403.noway}"
BUILD_TIMEOUT="${IPHONE_BUILD_TIMEOUT:-180}"

mkdir -p "$STATE"
chmod 700 "$STATE"

note() {
  printf '{ "chat": "%s", "command": "%s", "at": "%s", "pid": %s }\n' \
    "${IPHONE_CHAT_SLUG:-unknown}" "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$$" \
    > "$STATE/holder.json"
}

lock() {
  exec 9>"$STATE/lock"
  if ! python3 -c 'import fcntl,sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' 9 2>/dev/null; then
    echo "another chat is building, waiting for the lock..." >&2
    python3 -c 'import fcntl,sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX)' 9
  fi
}

run_with_timeout() {
  python3 - "$BUILD_TIMEOUT" "$@" <<'PY'
import os, signal, subprocess, sys

timeout = float(sys.argv[1])
proc = subprocess.Popen(sys.argv[2:], start_new_session=True)
try:
    sys.exit(proc.wait(timeout=timeout))
except subprocess.TimeoutExpired:
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            break
        try:
            proc.wait(timeout=5)
            break
        except subprocess.TimeoutExpired:
            continue
    sys.exit(124)
PY
}

build_app() {
  local status=0
  local destination="platform=iOS,id=$DEVICE_ID"
  local -a provisioning=(-allowProvisioningUpdates)
  if [ "$cmd" = build-generic ]; then
    destination="generic/platform=iOS"
    provisioning=()
  fi
  ( cd "$ROOT" && run_with_timeout xcodebuild \
      -project Parallax.xcodeproj \
      -scheme "$SCHEME" \
      -configuration "${CONFIGURATION:-Debug}" \
      -destination "$destination" \
      -derivedDataPath "$OUT" \
      "${provisioning[@]}" \
      build "$@" ) > "$STATE/build.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    tail -n 5 "$STATE/build.log" >&2
    echo "build timed out after ${BUILD_TIMEOUT}s, see $STATE/build.log" >&2
    return 1
  fi
  if [ "$status" -ne 0 ]; then
    tail -n 5 "$STATE/build.log" >&2
    echo "build failed, see $STATE/build.log" >&2
    return 1
  fi
  tail -n 3 "$STATE/build.log" >&2
  # Never choose an arbitrary .app from another configuration or an older run.
  local products="$OUT/Build/Products" config="${CONFIGURATION:-Debug}" productdir="" arg
  for arg in "$@"; do
    case "$arg" in
      BUILD_DIR=*) products="${arg#BUILD_DIR=}";;
      CONFIGURATION=*) config="${arg#CONFIGURATION=}";;
      CONFIGURATION_BUILD_DIR=*) productdir="${arg#CONFIGURATION_BUILD_DIR=}";;
    esac
  done
  local app="${productdir:-$products/$config-iphoneos}/Parallax.app"
  [ -d "$app" ] || { echo "build failed: expected product not found: $app" >&2; return 1; }
  echo "$app"
}

install_launch() {
  local app="$1" actual_id
  actual_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")" || return 1
  if [ "$actual_id" != "$BUNDLE_ID" ]; then
    echo "Refusing to install $actual_id: expected $BUNDLE_ID" >&2
    return 1
  fi
  xcrun devicectl device install app --device "$DEVICE_ID" "$app"
  xcrun devicectl device process launch --device "$DEVICE_ID" --terminate-existing "$BUNDLE_ID"
}

archive_app() {
  local archive="${1:-$STATE/Parallax.xcarchive}"
  local status=0
  rm -rf "$archive"
  ( cd "$ROOT" && run_with_timeout xcodebuild \
      -project Parallax.xcodeproj \
      -scheme "$SCHEME" \
      -configuration Release \
      -destination "generic/platform=iOS" \
      -archivePath "$archive" \
      -allowProvisioningUpdates \
      archive ) > "$STATE/archive.log" 2>&1 || status=$?
  if [ "$status" -eq 124 ]; then
    tail -n 5 "$STATE/archive.log" >&2
    echo "archive timed out after ${BUILD_TIMEOUT}s, see $STATE/archive.log" >&2
    return 1
  fi
  if [ "$status" -ne 0 ]; then
    rg -n 'error:|warning:.*(icon|orientation)' "$STATE/archive.log" | head -20 >&2 || true
    tail -n 5 "$STATE/archive.log" >&2
    echo "archive failed, see $STATE/archive.log" >&2
    return 1
  fi
  tail -n 3 "$STATE/archive.log" >&2
  echo "$archive"
}

run() {
  local cmd="${1:-all}"
  shift || true
  lock
  note "$cmd $*"
  case "$cmd" in
    build|build-generic)
      build_app "$@" ;;
    archive)
      archive_app "$@" ;;
    settings)
      ( cd "$ROOT" && run_with_timeout xcodebuild \
          -project Parallax.xcodeproj \
          -scheme "$SCHEME" \
          -configuration "${CONFIGURATION:-Debug}" \
          -destination generic/platform=iOS \
          -derivedDataPath "$OUT" \
          -disableAutomaticPackageResolution -skipPackageUpdates \
          -showBuildSettings "$@" ) ;;
    install)
      install_launch "$@" ;;
    all)
      APP="$(build_app "$@")" || exit 1
      install_launch "$APP" ;;
    wait)
      echo "lock is free" ;;
    *)
      echo "unknown command: $cmd" >&2; exit 2 ;;
  esac
  printf '{ "chat": "%s", "command": "%s", "at": "%s", "result": "ok" }\n' \
    "${IPHONE_CHAT_SLUG:-unknown}" "$cmd" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$STATE/last.json"
}

if [ "${1:-}" = "status" ]; then
  echo "device: $DEVICE_ID (iPhone Max)"
  if [ -f "$STATE/holder.json" ]; then
    echo "last lock holder:"; cat "$STATE/holder.json"
  fi
  if [ -f "$STATE/last.json" ]; then
    echo "last result:"; cat "$STATE/last.json"
  fi
  if [ -f "$STATE/build.log" ]; then
    echo "last build log lines:"; tail -n 3 "$STATE/build.log"
  fi
  exec 9>"$STATE/lock"
  if python3 -c 'import fcntl,sys; fcntl.flock(int(sys.argv[1]), fcntl.LOCK_EX | fcntl.LOCK_NB)' 9 2>/dev/null; then
    echo "lock: free"
  else
    echo "lock: busy (a build is running)"
  fi
  exit 0
fi

run "$@"
