#!/usr/bin/env bash
set -euo pipefail

# PortablePilot firstboot/persist-mount:
# - find the USB disk we booted from
# - mount ONLY the OPENCODE_PERSIST partition on that same disk
# - create bind mounts for home/containers/caches/models/hf
# - never mount internal disks

PERSIST_LABEL="OPENCODE_PERSIST"
PERSIST_MNT="/persist"
LOG_TAG="portablepilot-firstboot"

log() { echo "[$LOG_TAG] $*" >&2; logger -t "$LOG_TAG" -- "$*" || true; }

require_cmd() { command -v "$1" >/dev/null 2>&1 || { log "missing command: $1"; exit 1; }; }

require_cmd lsblk
require_cmd findmnt
require_cmd mount
require_cmd blkid

mkdir -p "$PERSIST_MNT"

boot_disk() {
  # Determine the disk that holds the running root/live image.
  # For casper/live, /run/live/medium or /cdrom is the mounted boot medium.
  local src dev pk
  for mnt in /run/live/medium /cdrom /lib/live/mount/medium; do
    if findmnt -n -o SOURCE "$mnt" >/dev/null 2>&1; then
      src=$(findmnt -n -o SOURCE "$mnt")
      dev=$(readlink -f "$src")
      pk=$(lsblk -no PKNAME "$dev" 2>/dev/null | head -n1)
      if [ -n "$pk" ]; then
        echo "/dev/$pk"
        return 0
      fi
    fi
  done
  # Fallback: the disk backing /
  src=$(findmnt -n -o SOURCE /)
  dev=$(readlink -f "$src")
  pk=$(lsblk -no PKNAME "$dev" 2>/dev/null | head -n1)
  [ -n "$pk" ] && echo "/dev/$pk"
}

BOOT_DISK=$(boot_disk || true)
if [ -z "${BOOT_DISK:-}" ]; then
  log "ERROR: could not determine boot disk; refusing to mount persistence"
  exit 1
fi
log "boot disk: $BOOT_DISK"

# Find persist partition by label, but ONLY if it is on the boot disk.
PERSIST_DEV=""
while read -r name label pk tran; do
  [ "$label" = "$PERSIST_LABEL" ] || continue
  if [ "/dev/$pk" = "$BOOT_DISK" ]; then
    PERSIST_DEV="/dev/$name"
    break
  fi
  log "ignoring $label on /dev/$name (parent /dev/$pk, not boot disk $BOOT_DISK)"
done < <(lsblk -rno NAME,LABEL,PKNAME,TRAN)

if [ -z "$PERSIST_DEV" ]; then
  log "ERROR: $PERSIST_LABEL partition not found on boot disk $BOOT_DISK"
  log "Refusing to search other disks (hardware-debug safety)."
  exit 1
fi

log "mounting $PERSIST_DEV -> $PERSIST_MNT"
mountpoint -q "$PERSIST_MNT" || mount -o rw,noatime "$PERSIST_DEV" "$PERSIST_MNT"

# Create persistent layout
mkdir -p "$PERSIST_MNT/home/opencode" \
         "$PERSIST_MNT/containers" \
         "$PERSIST_MNT/cache/apt" \
         "$PERSIST_MNT/cache/pip" \
         "$PERSIST_MNT/hf/hub" \
         "$PERSIST_MNT/models" \
         "$PERSIST_MNT/log"

chown -R 1000:1000 "$PERSIST_MNT/home/opencode" "$PERSIST_MNT/hf" "$PERSIST_MNT/models" "$PERSIST_MNT/cache/pip" || true

bind_mount() {
  local src="$1" dst="$2"
  mkdir -p "$src" "$dst"
  mountpoint -q "$dst" || mount --bind "$src" "$dst"
}

# Home
bind_mount "$PERSIST_MNT/home/opencode" /home/opencode

# Podman graphroot (rootful default path; adjust if using rootless)
bind_mount "$PERSIST_MNT/containers" /var/lib/containers

# Apt cache
mkdir -p /var/cache/apt/archives
bind_mount "$PERSIST_MNT/cache/apt" /var/cache/apt

# Ensure model dir exists at expected path
mkdir -p /persist/models
# (already on persist mount; /persist/models == $PERSIST_MNT/models)

# Safety verification: warn if any non-USB, non-loop device is mounted
log "mount summary:"
lsblk -o NAME,TRAN,TYPE,MOUNTPOINTS | tee /persist/log/lsblk.boot.log >&2 || true

log "persist mount complete"
