#!/bin/bash
# Narrow, temporary egress denial for the dedicated Noway runner user only.
set -euo pipefail
test "$(id -u)" = 0
test "$(hostname)" = fr2
uid=$(id -u noway-ci-runner)
[[ "$uid" =~ ^[0-9]+$ && "$uid" != 0 ]]
table=noway_fr2_ci
cd /var/lib/noway-ci-runner
runner=(runuser -u noway-ci-runner -- env HOME=/var/lib/noway-ci-runner XDG_RUNTIME_DIR=/run/user/$uid DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus)
case "${1:-}" in
  start)
    if nft list table inet "$table" >/dev/null 2>&1; then echo 'Noway runner guard is already present; inspect the prior job.' >&2; exit 1; fi
    # Reject local destinations (including this host's public interfaces), reserved/private IPv4 and all IPv6.
    # Rules are socket-UID scoped; other host users/services are unaffected.
    nft -f - <<RULES
add table inet $table
add chain inet $table output { type filter hook output priority -150; policy accept; }
add rule inet $table output meta skuid $uid fib daddr type local counter reject
add rule inet $table output meta skuid $uid ip daddr { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.0.0.0/24, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 } counter reject
add rule inet $table output meta skuid $uid meta nfproto ipv6 counter reject
RULES
    ;;
  stop)
    test -z "$("${runner[@]}" podman ps --filter label=noway-ci-ephemeral=true --format '{{.Names}}')"
    if "${runner[@]}" systemctl --user list-units --state=active,activating --no-legend --plain 'noway-ci-job-*.service' | grep -q '^noway-ci-job-'; then echo 'Noway runner still active: leaving its egress guard in place.' >&2; exit 1; fi
    if nft list table inet "$table" >/dev/null 2>&1; then nft delete table inet "$table"; fi
    ;;
  *) echo 'Use runner-guard.sh start|stop' >&2; exit 64 ;;
esac
