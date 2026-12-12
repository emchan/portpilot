#!/usr/bin/env bash
set -euo pipefail

# PortablePilot network bootstrap:
# - if already online, exit
# - if no network and Wi-Fi present, launch nmtui for interactive selection

LOG_TAG="portablepilot-network"
log() { echo "[$LOG_TAG] $*" >&2; logger -t "$LOG_TAG" -- "$*" || true; }

is_online() {
  # Check for a default route / basic connectivity
  ip route show default | grep -q . && return 0
  return 1
}

has_wifi() {
  command -v nmcli >/dev/null 2>&1 || return 1
  nmcli -t -f TYPE device status 2>/dev/null | grep -q '^wifi$'
}

if is_online; then
  log "network already up"
  exit 0
fi

log "no default route detected"

if ! has_wifi; then
  log "no wifi device detected; skipping nmtui"
  exit 0
fi

log "launching nmtui on tty1 for Wi-Fi selection"
# Show on console; nmtui is interactive
if [ -t 0 ]; then
  nmtui
else
  # When run under systemd with TTYPath=/dev/tty1
  nmtui </dev/tty1 >/dev/tty1 2>&1 || true
fi

# Give NM a moment to connect
for i in $(seq 1 20); do
  if is_online; then
    log "network connected"
    exit 0
  fi
  sleep 1
done

log "WARNING: still offline after nmtui; continuing (local LLM still works)"
exit 0
