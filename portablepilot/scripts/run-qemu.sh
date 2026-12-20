#!/usr/bin/env bash
set -euo pipefail

# Boot the PortablePilot ISO in QEMU with a persistent virtio disk.
#
# Usage: run-qemu.sh [iso]
# Env:   MEM, CPUS, PERSIST_IMG, PERSIST_SIZE, DISPLAY_MODE (auto|gtk|sdl|curses|none)

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ISO="${1:-${ISO:-$ROOT_DIR/out/portablepilot.iso}}"
PERSIST_IMG="${PERSIST_IMG:-$ROOT_DIR/out/persist.img}"
PERSIST_SIZE="${PERSIST_SIZE:-32G}"
MEM="${MEM:-8G}"
CPUS="${CPUS:-4}"
DISPLAY_MODE="${DISPLAY_MODE:-auto}"

log() { echo "[run-qemu] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

command -v qemu-system-x86_64 >/dev/null 2>&1 || \
  die "qemu-system-x86_64 not found (apt install qemu-system-x86)"
[ -f "$ISO" ] || die "ISO not found: $ISO (run ./run.sh or scripts/build-iso.sh first)"

mkdir -p "$(dirname "$PERSIST_IMG")"
if [ ! -f "$PERSIST_IMG" ]; then
  command -v qemu-img >/dev/null 2>&1 || die "qemu-img not found"
  log "creating sparse persist disk $PERSIST_IMG ($PERSIST_SIZE)"
  qemu-img create -f raw "$PERSIST_IMG" "$PERSIST_SIZE" >/dev/null
fi

if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
  accel=(-machine accel=kvm:tcg -cpu max)
else
  log "KVM unavailable; using TCG (slow)"
  accel=(-machine accel=tcg -cpu max)
fi

if [ "$DISPLAY_MODE" = "auto" ]; then
  if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    DISPLAY_MODE=gtk
  else
    DISPLAY_MODE=curses
  fi
fi

case "$DISPLAY_MODE" in
  none) display=(-nographic) ;;
  gtk|sdl|curses) display=(-display "$DISPLAY_MODE") ;;
  *) die "unsupported DISPLAY_MODE: $DISPLAY_MODE (auto|gtk|sdl|curses|none)" ;;
esac

log "booting $ISO (mem=$MEM cpus=$CPUS display=$DISPLAY_MODE persist=$PERSIST_IMG)"
exec qemu-system-x86_64 \
  -name PortablePilot \
  -m "$MEM" -smp "$CPUS" "${accel[@]}" \
  -boot order=d \
  -cdrom "$ISO" \
  -drive file="$PERSIST_IMG",format=raw,if=virtio \
  -nic user,model=virtio-net-pci \
  "${display[@]}"
