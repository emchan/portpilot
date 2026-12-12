#!/usr/bin/env bash
set -euo pipefail

# Flash PortablePilot ISO to a USB device and create the OPENCODE_PERSIST partition.
# WARNING: this erases the target device.

usage() {
  echo "Usage: sudo $0 /dev/sdX path/to/portablepilot.iso" >&2
  exit 1
}

[ "${EUID:-$(id -u)}" -eq 0 ] || { echo "run as root" >&2; exit 1; }
[ $# -eq 2 ] || usage

DEV="$1"
ISO="$2"
[ -b "$DEV" ] || { echo "not a block device: $DEV" >&2; exit 1; }
[ -f "$ISO" ] || { echo "ISO not found: $ISO" >&2; exit 1; }

echo "ABOUT TO ERASE $DEV" >&2
lsblk -o NAME,SIZE,MODEL,TRAN,TYPE,MOUNTPOINTS "$DEV" >&2 || true
read -r -p "Type ERASE to continue: " confirm
[ "$confirm" = "ERASE" ] || { echo "aborted"; exit 1; }

echo "[flash] writing ISO to $DEV"
dd if="$ISO" of="$DEV" bs=4M conv=fsync status=progress
sync

echo "[flash] creating OPENCODE_PERSIST partition (remaining space)"
# Create a new partition after the ISO content. Assumes GPT; adjust for MBR if needed.
# This uses sgdisk to append a partition.
partprobe "$DEV" || true
sleep 1

sgdisk -e "$DEV" || true
sgdisk -n 0:0:0 -t 0:8300 -c 0:OPENCODE_PERSIST "$DEV"
partprobe "$DEV" || true
sleep 1

# Resolve partition name
if [ -b "${DEV}3" ]; then PART="${DEV}3";
elif [ -b "${DEV}p3" ]; then PART="${DEV}p3";
else
  echo "[flash] could not determine persist partition; create/format OPENCODE_PERSIST manually" >&2
  exit 1
fi

echo "[flash] formatting $PART as ext4 (label OPENCODE_PERSIST)"
mkfs.ext4 -F -L OPENCODE_PERSIST "$PART"

echo "[flash] done. Persist partition: $PART"
echo "[flash] mount it and copy models/bonsai-27b-1bit.gguf to <mount>/models/"
