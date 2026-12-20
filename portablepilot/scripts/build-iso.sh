#!/usr/bin/env bash
set -euo pipefail

die() { log "ERROR: $*"; exit 1; }

# Build PortablePilot hybrid ISO using live-build.
# This version runs inside the portablepilot-builder container, where:
#   /live-build-auto-config/auto/config  -> lb config source (live-build expects auto/config)
#   /portablepilot.list.chroot           -> package list (goes to config/package-lists/)
# All paths inside the build directory must match live-build 3.x conventions.

ROOT_DIR="/"
BUILD_DIR="$ROOT_DIR/live-build"
OUT_DIR="$ROOT_DIR/out"

mkdir -p "$BUILD_DIR" "$OUT_DIR"

log() { echo "[build-iso] $*" >&2; }
require_cmd() { command -v "$1" >/dev/null 2>&1 || { log "missing: $1"; exit 1; }; }

# Ensure we have the auto/config and package list in place.
[ -f /live-build-auto-config/auto/config ] || die "/live-build-auto-config/auto/config missing"
[ -f /portablepilot.list.chroot ] || die "/portablepilot.list.chroot missing"

log "syncing live-build config"
# Copy auto/config to the location live-build expects: BUILD_DIR/auto/config
cp -a /live-build-auto-config/auto/config "$BUILD_DIR/auto/config"

# Create includes.chroot structure and copy files
mkdir -p "$BUILD_DIR/config/includes.chroot/usr/local/bin"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/systemd/system"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/udev/rules.d"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/nftables"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/opencode"
mkdir -p "$BUILD_DIR/config/includes.chroot/etc/profile.d"

# Copy overlay files (these are the project's overlay contents)
cp -a /overlay/.* "$BUILD_DIR/config/includes.chroot/" 2>/dev/null || true
cp -a /overlay/* "$BUILD_DIR/config/includes.chroot/" 2>/dev/null || true

# Copy scripts into includes.chroot/usr/local/bin
cp -a /scripts/firstboot.sh "$BUILD_DIR/config/includes.chroot/usr/local/bin/portablepilot-firstboot"
cp -a /scripts/network-bootstrap.sh "$BUILD_DIR/config/includes.chroot/usr/local/bin/portablepilot-network-bootstrap"
cp -a /scripts/setup-gpu-drivers.sh "$BUILD_DIR/config/includes.chroot/usr/local/bin/portablepilot-setup-gpu"
cp -a /scripts/opencode-autologin.sh "$BUILD_DIR/config/includes.chroot/usr/local/bin/portablepilot-opencode-autologin"

# Copy systemd units (skip the ones we don't want baked in)
for f in config/systemd/*.service; do
  [ -f "$f" ] || continue
  base=$(basename "$f")
  case "$base" in
    persist-mount.service|gpu-setup.service|network-bootstrap.service|llm-server.service|opencode-pair.service)
      cp -a "$f" "$BUILD_DIR/config/includes.chroot/etc/systemd/system/"
      ;;
  esac
done

# Copy udev rules and nftables config
cp -a /config/udev/*.rules "$BUILD_DIR/config/includes.chroot/etc/udev/rules.d/"
cp -a /config/nftables/*.nft "$BUILD_DIR/config/includes.chroot/etc/nftables/"
cp -a /config/opencode/opencode.json "$BUILD_DIR/config/includes.chroot/etc/opencode/opencode.json"

# Tell lb to install the packages from our list (live-build 3.x expects config/package-lists/*.list.chroot)
mkdir -p "$BUILD_DIR/config/package-lists"
cp /portablepilot.list.chroot "$BUILD_DIR/config/package-lists/portablepilot.list.chroot"

log "Starting lb build in $BUILD_DIR"
cd "$BUILD_DIR"
lb config --mode ubuntu --distribution noble --architecture amd64
sudo lb build

# Move the resulting ISO to out/
mv "$BUILD_DIR/live-build.hybrid.iso" "$OUT_DIR/portablepilot.iso"
rm -rf "$BUILD_DIR"

log "ISO built: $OUT_DIR/portablepilot.iso"