#!/bin/bash
set -euo pipefail
umask 077
mode=$1
label=$2
[[ "$label" =~ ^fr2-noway-[0-9a-f]{32}$ ]]
case "$mode" in
  preflight) image=localhost/noway-fr2-runner:2.339.1; cpu=4; mem=8g ;;
  icons) image=localhost/noway-fr2-runner:swift-actool; cpu=6; mem=16g ;;
  release-qualification) image=localhost/noway-fr2-runner:x86sim-0.24.2-oss; cpu=6; mem=16g ;;
  *) exit 64 ;;
esac
registration_file=$3
test -f "$registration_file" && test ! -L "$registration_file"
exec 3<"$registration_file"
rm -f -- "$registration_file"
exec podman run --rm --name "$label" --label noway-ci-ephemeral=true --cap-drop=ALL --security-opt=no-new-privileges --network=slirp4netns:allow_host_loopback=false --dns=1.1.1.1 --cpus="$cpu" --memory="$mem" --pids-limit=2048 -i "$image" bash -c 'read -r registration; label=$1; ./config.sh --unattended --url https://github.com/wtf403/noway --token "$registration" --name "$label" --ephemeral --no-default-labels --labels "$label" --work _work --disableupdate; unset registration; exec ./run.sh' _ "$label" <&3
