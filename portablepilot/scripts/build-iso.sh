#!/usr/bin/env bash
set -euo pipefail

# Build PortablePilot hybrid ISO using live-build.
# Run on an Ubuntu host with: sudo apt install live-build debootstrap xorriso squashfs-tools

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BUILD_DIR="$ROOT_DIR/build/live-build"
OUT_DIR="$ROOT_DIR/out"

mkdir -p "$BUILD_DIR" "$OUT_DIR"

log() { echo "[build-iso] $*" >&2; }

require_cmd() { command -v "$1" >/dev/null 2>&1 || { log "missing: $1"; exit 1; }; }
require_cmd lb

log "syncing live-build config"
rsync -a --delete "$ROOT_DIR/live-build/" "$BUILD_DIR/config/"

# Copy overlay and config payloads into includes.chroot
mkdir -p "$BUILD_DIR/config/includes.chroot/usr/local/bin"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/systemd/system"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/udev/rules.d"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/nftables"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/opencode"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/profile.d"

cp -a "$ROOT_DIR/overlay/." "$BUILD_DIR/config/includes.chroot/"
cp -a "$ROOT_DIR/scripts/firstboot.sh" "$BUILD_DIR/config/includes.chroot/usr/local/bin/portablepilot-firstboot"
cp -a "$ROOT_DIR/scripts/network-bootstrap.sh" "$BUILD_DIR/config/includes.chroot/usr/local/bin/portablepilot-network-bootstrap"
cp -a "$ROOT_DIR/scripts/setup-gpu-drivers.sh" "$BUILD_DIR/config/includes.chroot/usr/local/bin/portablepilot-setup-gpu"
cp -a "$ROOT_DIR/config/systemd/"*.service "$BUILD_DIR/config/includes.chroot/etc/systemd/system/"
cp -a "$ROOT_DIR/config/udev/"*.rules "$BUILD_DIR/config/includes.chroot/etc/udev/rules.d/"
cp -a "$ROOT_DIR/config/nftables/"*.nft "$BUILD_DIR/config/includes.chroot/etc/nftables/"
cp -a "$ROOT_DIR/config/opencode/opencode.json" "$BUILD_DIR/config/includes.chroot/etc/opencode/opencode.json"

log "NOTE: this is a skeleton. Complete live-build auto/config and hooks before first real build."
log "Starting lb build in $BUILD_DIR"

cd "$BUILD_DIR"
# lb config   # uncomment once auto/config is authored
# sudo lb build

log "Build skeleton prepared. ISO output expected under $BUILD_DIR (then copy to $OUT_DIR/portablepilot.iso)."
