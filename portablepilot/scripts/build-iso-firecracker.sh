#!/usr/bin/env bash
set -euo pipefail

# Build the PortablePilot ISO inside a Firecracker microVM (KVM).
# This avoids Podman container mount/GPG quirks by using a real VM.
#
# Prerequisites (host):
#   - Linux with KVM (/dev/kvm accessible)
#   - curl, ssh-keygen, python3, e2fsprogs (mkfs.ext4), rsync, tar
#   - firecracker binary (downloaded automatically if missing)
#   - a Linux kernel (vmlinux) and an Ubuntu rootfs image (see below)
#
# Usage:
#   ./scripts/build-iso-firecracker.sh
#
# Env:
#   FC_VERSION   Firecracker version to download if missing (default: 1.10.1)
#   WORKDIR      Working directory (default: $HOME/portablepilot-fc)
#   VCPUS        VM vCPUs (default: 4)
#   MEM_MB       VM RAM in MB (default: 4096)
#   DISK_GB      Build disk size in GB (default: 40)
#   KERNEL       Path to vmlinux (default: $WORKDIR/vmlinux)
#   ROOTFS       Path to base rootfs ext4 image (default: $WORKDIR/rootfs.ext4)
#   TAP_NAME     TAP device name (default: fcbuildtap0)
#   TAP_IP       Host TAP IP (default: 172.16.0.1)
#   VM_IP        VM IP (default: 172.16.0.2)
#
# Notes:
# - Firecracker boots a kernel+rootfs directly (no BIOS). You must provide a
#   compatible vmlinux and an Ubuntu rootfs image. The script can download a
#   Firecracker CI kernel/rootfs as a starting point, but for a reliable Ubuntu
#   noble build you should supply an Ubuntu 24.04 rootfs (cloud image converted
#   to ext4) and a matching vmlinux.
# - Networking uses a TAP device; you may need sudo for TAP setup.
# - The repo is copied into the VM over SSH and the ISO is copied back.

FC_VERSION="${FC_VERSION:-1.10.1}"
WORKDIR="${WORKDIR:-$HOME/portablepilot-fc}"
VCPUS="${VCPUS:-4}"
MEM_MB="${MEM_MB:-4096}"
DISK_GB="${DISK_GB:-40}"
KERNEL="${KERNEL:-$WORKDIR/vmlinux}"
ROOTFS="${ROOTFS:-$WORKDIR/rootfs.ext4}"
TAP_NAME="${TAP_NAME:-fcbuildtap0}"
TAP_IP="${TAP_IP:-172.16.0.1}"
VM_IP="${VM_IP:-172.16.0.2}"

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT_DIR="$ROOT_DIR/out"
mkdir -p "$WORKDIR" "$OUT_DIR"

log() { echo "[fc-build] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

arch=$(uname -m)
case "$arch" in
  x86_64|aarch64) ;;
  *) die "unsupported arch: $arch" ;;
esac

ensure_firecracker() {
  if command -v firecracker >/dev/null 2>&1; then
    FC_BIN="$(command -v firecracker)"
    return
  fi
  FC_BIN="$WORKDIR/firecracker"
  if [ -x "$FC_BIN" ]; then return; fi
  log "downloading firecracker v${FC_VERSION} ($arch)"
  local url="https://github.com/firecracker-microvm/firecracker/releases/download/v${FC_VERSION}/firecracker-v${FC_VERSION}-${arch}.tgz"
  curl -fL --retry 3 -o "$WORKDIR/fc.tgz" "$url"
  tar -xzf "$WORKDIR/fc.tgz" -C "$WORKDIR"
  mv "$WORKDIR/release-v${FC_VERSION}-${arch}/firecracker-v${FC_VERSION}-${arch}" "$FC_BIN"
  chmod +x "$FC_BIN"
  rm -rf "$WORKDIR/release-v${FC_VERSION}-${arch}" "$WORKDIR/fc.tgz"
}

prepare_ubuntu_noble() {
  # Best-effort helper: Ubuntu 24.04 rootfs + a Firecracker CI vmlinux.
  # The CI kernel is not an Ubuntu kernel, but is usually sufficient to boot
  # an Ubuntu userspace for a build. For full fidelity, supply your own KERNEL.
  local arch="$1"
  local ci_base="https://s3.amazonaws.com/spec.ccfc.min"
  local kernel_url rootfs_url
  # Firecracker CI provides a vmlinux and an ubuntu rootfs (versioned); pick a stable path.
  # Users can override by setting KERNEL_URL/ROOTFS_URL.
  if [ "$arch" = "x86_64" ]; then
    kernel_url="${KERNEL_URL:-${ci_base}/firecracker-ci/v1.10/${arch}/vmlinux-6.1.102}"
    rootfs_url="${ROOTFS_URL:-${ci_base}/firecracker-ci/v1.10/${arch}/ubuntu-24.04.squashfs.upstream}"
  else
    kernel_url="${KERNEL_URL:-${ci_base}/firecracker-ci/v1.10/${arch}/vmlinux-6.1.102}"
    rootfs_url="${ROOTFS_URL:-${ci_base}/firecracker-ci/v1.10/${arch}/ubuntu-24.04.squashfs.upstream}"
  fi

  mkdir -p "$WORKDIR"
  if [ ! -f "$KERNEL" ]; then
    log "downloading kernel: $kernel_url"
    curl -fL --retry 3 -o "$KERNEL" "$kernel_url"
  fi
  if [ ! -f "$ROOTFS" ]; then
    log "downloading base rootfs: $rootfs_url"
    local dl="$WORKDIR/rootfs.download"
    curl -fL --retry 3 -o "$dl" "$rootfs_url"
    case "$dl" in
      *.squashfs*|*)
        ;;
    esac
    # If it's a squashfs, unsquash into an ext4 image
    if file "$dl" | grep -qi squashfs; then
      need unsquashfs
      local tmp="$WORKDIR/rootfs.unsquash"
      rm -rf "$tmp"
      unsquashfs -d "$tmp" "$dl" >/dev/null
      log "creating ext4 rootfs image from squashfs"
      local size_mb
      size_mb=$(du -sm "$tmp" | awk '{print $1}')
      size_mb=$((size_mb + 1024))
      truncate -s "${size_mb}M" "$ROOTFS"
      mkfs.ext4 -F -d "$tmp" "$ROOTFS" >/dev/null
      rm -rf "$tmp" "$dl"
    elif file "$dl" | grep -qi "ext4\|filesystem"; then
      mv "$dl" "$ROOTFS"
    else
      # Assume it's already a usable rootfs image
      mv "$dl" "$ROOTFS"
    fi
  fi
}

ensure_kernel_rootfs() {
  if [ -f "$KERNEL" ] && [ -f "$ROOTFS" ]; then
    log "using kernel=$KERNEL rootfs=$ROOTFS"
    return
  fi
  if [ "${PREPARE_UBUNTU:-0}" = "1" ]; then
    prepare_ubuntu_noble "$arch"
    return
  fi
  log "kernel/rootfs not found."
  log "Provide them via KERNEL=... ROOTFS=... (Ubuntu 24.04 rootfs ext4 + matching vmlinux),"
  log "or rerun with PREPARE_UBUNTU=1 to download a Firecracker CI kernel + Ubuntu rootfs (best-effort)."
  log "You can also override KERNEL_URL/ROOTFS_URL when using PREPARE_UBUNTU=1."
  die "missing KERNEL or ROOTFS"
}

setup_tap() {
  log "setting up TAP $TAP_NAME ($TAP_IP -> VM $VM_IP)"
  if ip link show "$TAP_NAME" >/dev/null 2>&1; then
    log "tap $TAP_NAME already exists"
    return
  fi
  sudo ip tuntap add "$TAP_NAME" mode tap
  sudo ip addr add "${TAP_IP}/24" dev "$TAP_NAME"
  sudo ip link set "$TAP_NAME" up
  # basic NAT for VM internet access (best-effort)
  sudo sysctl -w net.ipv4.ip_forward=1 >/dev/null
  local iface
  iface=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -1)
  if [ -n "$iface" ]; then
    sudo iptables -t nat -C POSTROUTING -o "$iface" -j MASQUERADE 2>/dev/null || \
      sudo iptables -t nat -A POSTROUTING -o "$iface" -j MASQUERADE || true
    sudo iptables -C FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
      sudo iptables -A FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT || true
    sudo iptables -C FORWARD -i "$TAP_NAME" -o "$iface" -j ACCEPT 2>/dev/null || \
      sudo iptables -A FORWARD -i "$TAP_NAME" -o "$iface" -j ACCEPT || true
  fi
}

cleanup() {
  set +e
  if [ -n "${FC_PID:-}" ] && kill -0 "$FC_PID" 2>/dev/null; then
    log "stopping firecracker (pid $FC_PID)"
    sudo kill "$FC_PID" 2>/dev/null || true
  fi
  rm -f "$API_SOCK" 2>/dev/null || true
}
trap cleanup EXIT

prepare_build_disk() {
  BUILD_DISK="$WORKDIR/build-disk.ext4"
  if [ -f "$BUILD_DISK" ]; then
    log "reusing existing build disk $BUILD_DISK (delete it to recreate)"
    return
  fi
  log "creating ${DISK_GB}G build disk $BUILD_DISK"
  truncate -s "${DISK_GB}G" "$BUILD_DISK"
  mkfs.ext4 -F -L PPBUILD "$BUILD_DISK" >/dev/null
  # copy repo into disk
  local mnt="$WORKDIR/mnt"
  mkdir -p "$mnt"
  sudo mount -o loop "$BUILD_DISK" "$mnt"
  sudo mkdir -p "$mnt/portablepilot" "$mnt/out"
  sudo rsync -a --delete \
    --exclude 'out/' --exclude 'live-build/' --exclude '.git/' \
    "$ROOT_DIR/" "$mnt/portablepilot/"
  sudo umount "$mnt"
}

prepare_rootfs_overlay() {
  # Copy rootfs so we don't mutate the base image; inject SSH key + network config via chroot mount.
  VM_ROOTFS="$WORKDIR/vm-rootfs.ext4"
  log "preparing VM rootfs $VM_ROOTFS"
  cp -f "$ROOTFS" "$VM_ROOTFS"
  # grow rootfs a bit for packages
  truncate -s 8G "$VM_ROOTFS"
  e2fsck -pf "$VM_ROOTFS" >/dev/null 2>&1 || true
  resize2fs "$VM_ROOTFS" >/dev/null 2>&1 || true

  SSH_KEY="$WORKDIR/id_fc"
  if [ ! -f "$SSH_KEY" ]; then
    ssh-keygen -t ed25519 -N '' -f "$SSH_KEY" >/dev/null
  fi

  local mnt="$WORKDIR/mnt-root"
  mkdir -p "$mnt"
  sudo mount -o loop "$VM_ROOTFS" "$mnt"

  # SSH key for root
  sudo mkdir -p "$mnt/root/.ssh"
  sudo bash -c "cat '$SSH_KEY.pub' >> '$mnt/root/.ssh/authorized_keys'"
  sudo chmod 700 "$mnt/root/.ssh" || true
  sudo chmod 600 "$mnt/root/.ssh/authorized_keys" || true

  # static network (systemd-networkd) - works on Ubuntu cloud images
  sudo mkdir -p "$mnt/etc/systemd/network"
  sudo tee "$mnt/etc/systemd/network/10-fc.network" >/dev/null <<NET
[Match]
Name=eth0

[Network]
Address=${VM_IP}/24
Gateway=${TAP_IP}
DNS=1.1.1.1
NET

  # boot script: mount build disk, run build, write marker
  sudo tee "$mnt/usr/local/bin/portablepilot-fc-build.sh" >/dev/null <<'BUILD'
#!/usr/bin/env bash
set -euxo pipefail
mkdir -p /mnt/build
mount /dev/vdb /mnt/build || true
mkdir -p /mnt/build/out
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y live-build debootstrap qemu-utils squashfs-tools xorriso rsync ca-certificates curl git
cd /mnt/build/portablepilot
bash ./run.sh --rebuild || (echo FAILED > /mnt/build/out/BUILD_STATUS; exit 1)
echo OK > /mnt/build/out/BUILD_STATUS
sync
poweroff || true
BUILD
  sudo chmod +x "$mnt/usr/local/bin/portablepilot-fc-build.sh"

  # systemd service to run once
  sudo tee "$mnt/etc/systemd/system/portablepilot-fc-build.service" >/dev/null <<'UNIT'
[Unit]
Description=PortablePilot ISO build (Firecracker)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/portablepilot-fc-build.sh
StandardOutput=journal+console
StandardError=journal+console

[Install]
WantedBy=multi-user.target
UNIT
  # enable service (symlink)
  sudo mkdir -p "$mnt/etc/systemd/system/multi-user.target.wants"
  sudo ln -sf /etc/systemd/system/portablepilot-fc-build.service \
    "$mnt/etc/systemd/system/multi-user.target.wants/portablepilot-fc-build.service" || true

  # ensure sshd is enabled (best effort)
  sudo mkdir -p "$mnt/etc/systemd/system/multi-user.target.wants"
  if [ -e "$mnt/lib/systemd/system/ssh.service" ]; then
    sudo ln -sf /lib/systemd/system/ssh.service "$mnt/etc/systemd/system/multi-user.target.wants/ssh.service" || true
  fi

  sudo umount "$mnt"
}

start_firecracker() {
  API_SOCK="$WORKDIR/fc.sock"
  rm -f "$API_SOCK"
  log "starting firecracker ($FC_BIN)"
  "$FC_BIN" --api-sock "$API_SOCK" >/tmp/firecracker-build.log 2>&1 &
  FC_PID=$!
  sleep 0.5
  kill -0 "$FC_PID" 2>/dev/null || die "firecracker failed to start (see /tmp/firecracker-build.log)"

  # configure VM
  curl --unix-socket "$API_SOCK" -sS -X PUT 'http://localhost/boot-source' \
    -H 'Accept: application/json' -H 'Content-Type: application/json' \
    -d "{\"kernel_image_path\": \"$KERNEL\", \"boot_args\": \"console=ttyS0 reboot=k panic=1 pci=off root=/dev/vda rw\"}"

  curl --unix-socket "$API_SOCK" -sS -X PUT 'http://localhost/drives/rootfs' \
    -H 'Accept: application/json' -H 'Content-Type: application/json' \
    -d "{\"drive_id\": \"rootfs\", \"path_on_host\": \"$VM_ROOTFS\", \"is_root_device\": true, \"is_read_only\": false}"

  curl --unix-socket "$API_SOCK" -sS -X PUT 'http://localhost/drives/build' \
    -H 'Accept: application/json' -H 'Content-Type: application/json' \
    -d "{\"drive_id\": \"build\", \"path_on_host\": \"$BUILD_DISK\", \"is_root_device\": false, \"is_read_only\": false}"

  curl --unix-socket "$API_SOCK" -sS -X PUT 'http://localhost/network-interfaces/eth0' \
    -H 'Accept: application/json' -H 'Content-Type: application/json' \
    -d "{\"iface_id\": \"eth0\", \"guest_mac\": \"AA:FC:00:00:00:01\", \"host_dev_name\": \"$TAP_NAME\"}"

  curl --unix-socket "$API_SOCK" -sS -X PUT 'http://localhost/machine-config' \
    -H 'Accept: application/json' -H 'Content-Type: application/json' \
    -d "{\"vcpu_count\": ${VCPUS}, \"mem_size_mib\": ${MEM_MB}, \"smt\": false}"

  curl --unix-socket "$API_SOCK" -sS -X PUT 'http://localhost/actions' \
    -H 'Accept: application/json' -H 'Content-Type: application/json' \
    -d '{"action_type": "InstanceStart"}'

  log "VM started (pid $FC_PID). It will build the ISO then power off."
  log "Serial/log: /tmp/firecracker-build.log"
}

wait_for_result() {
  log "waiting for build to finish (polling build disk for out/BUILD_STATUS)..."
  local mnt="$WORKDIR/mnt-out"
  mkdir -p "$mnt"
  for i in $(seq 1 720); do
    if ! kill -0 "$FC_PID" 2>/dev/null; then
      log "firecracker exited"
      break
    fi
    sleep 10
  done

  # mount build disk read-only to fetch result
  sudo mount -o loop,ro "$BUILD_DISK" "$mnt"
  if [ -f "$mnt/out/portablepilot.iso" ]; then
    cp -f "$mnt/out/portablepilot.iso" "$OUT_DIR/portablepilot.iso"
    log "ISO copied to $OUT_DIR/portablepilot.iso"
  else
    log "ISO not found in build disk; check $mnt/out/BUILD_STATUS and /tmp/firecracker-build.log"
  fi
  if [ -f "$mnt/out/BUILD_STATUS" ]; then
    log "BUILD_STATUS: $(cat "$mnt/out/BUILD_STATUS")"
  fi
  sudo umount "$mnt"
}

main() {
  need curl
  need python3
  need mkfs.ext4
  need rsync
  need ssh-keygen
  [ -e /dev/kvm ] || die "/dev/kvm not available (KVM required)"
  ensure_firecracker
  ensure_kernel_rootfs
  setup_tap
  prepare_build_disk
  prepare_rootfs_overlay
  start_firecracker
  wait_for_result
  log "done. ISO (if built): $OUT_DIR/portablepilot.iso"
}

main "$@"
