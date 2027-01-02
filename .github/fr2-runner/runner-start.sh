#!/bin/bash
set -euo pipefail
umask 077
test "$(id -u)" = 0
test "$(hostname)" = fr2
mode=${1:-}
label=${2:-}
[[ "$label" =~ ^fr2-noway-[0-9a-f]{32}$ ]] || { echo 'A fresh one-job FR2 Noway label is required.' >&2; exit 64; }
case "$mode" in
  preflight) image=localhost/noway-fr2-runner:2.339.1 ;;
  icons) image=localhost/noway-fr2-runner:swift-actool ;;
  release-qualification) image=localhost/noway-fr2-runner:x86sim-0.24.2-oss ;;
  *) echo 'Use preflight, icons or release-qualification. FR2 cannot sign a device archive.' >&2; exit 64 ;;
esac
uid=$(id -u noway-ci-runner)
runner=(runuser -u noway-ci-runner -- env HOME=/var/lib/noway-ci-runner XDG_RUNTIME_DIR=/run/user/$uid DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus)
cd /var/lib/noway-ci-runner
# Serialize admission and detect an already scheduled user unit before its container exists.
exec 9>/run/lock/noway-fr2-runner-start.lock
flock -n 9 || { echo 'A Noway runner launch is already in progress.' >&2; exit 1; }
"${runner[@]}" podman image exists "$image"
test -z "$("${runner[@]}" podman ps --filter label=noway-ci-ephemeral=true --format '{{.Names}}')"
if "${runner[@]}" systemctl --user list-units --state=active,activating --no-legend --plain 'noway-ci-job-*.service' | grep -q '^noway-ci-job-'; then echo 'A Noway runner job is active.' >&2; exit 1; fi
guard_started=0
reg=''
cleanup() {
  [[ -z "$reg" ]] || rm -f -- "$reg"
  if [[ "$guard_started" == 1 ]]; then /usr/local/lib/noway-ci/runner-guard.sh stop || true; fi
}
trap cleanup EXIT
/usr/local/lib/noway-ci/runner-guard.sh start
guard_started=1
reg=$(mktemp /var/lib/noway-ci-runner/session/registration.XXXXXXXX)
cat > "$reg"
test -s "$reg"
chown noway-ci-runner:noway-ci-runner "$reg"
chmod 0400 "$reg"
"${runner[@]}" systemd-run --user --unit="noway-ci-job-$label" --property=WorkingDirectory=/var/lib/noway-ci-runner --property=RuntimeMaxSec=5400 /usr/local/lib/noway-ci/runner-entry.sh "$mode" "$label" "$reg"
trap - EXIT
