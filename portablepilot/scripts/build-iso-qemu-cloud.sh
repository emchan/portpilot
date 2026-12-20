#!/usr/bin/env bash
set -euo pipefail

# Build the PortablePilot ISO inside a QEMU Ubuntu cloud-image VM.
# Automates the VM over the serial console (no GUI required).
#
# Usage:
#   ./scripts/build-iso-qemu-cloud.sh
#
# Env:
#   IMAGE_URL     Cloud image URL (default: Ubuntu 24.04 noble amd64)
#   IMAGE         Local qcow2 image path (default: $WORKDIR/ubuntu-cloudimg.qcow2)
#   WORKDIR       Working dir for image/seed (default: $ROOT_DIR/out/qemu-build)
#   DISK_SIZE     Extra disk to add to image (default: +40G)
#   MEM           VM RAM (default: 4G)
#   CPUS          VM CPUs (default: 4)
#   SSH_PORT      Host port forwarded to VM ssh (default: 2222, for manual debug)
#   VM_USER       Cloud-init user (default: ubuntu)
#   VM_PASS       Cloud-init password (default: ubuntu)
#   REBUILD       If "no", reuse existing VM disk as-is (default: yes)
#
# Notes:
# - Requires: qemu-system-x86_64, qemu-img, python3, cloud-localds (or genisoimage/xorrisofs).
# - Uses KVM when available.
# - Shares the repo into the VM via 9p (virtio-9p) and runs the build there.
# - The ISO is copied to ./out/portablepilot.iso on success.

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORKDIR="${WORKDIR:-$ROOT_DIR/out/qemu-build}"
IMAGE_URL="${IMAGE_URL:-https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img}"
IMAGE="${IMAGE:-$WORKDIR/ubuntu-cloudimg.qcow2}"
DISK_SIZE="${DISK_SIZE:-+40G}"
MEM="${MEM:-8G}"
CPUS="${CPUS:-6}"
SSH_PORT="${SSH_PORT:-2222}"
VM_USER="${VM_USER:-ubuntu}"
VM_PASS="${VM_PASS:-ubuntu}"
REBUILD="${REBUILD:-yes}"

log() { echo "[qemu-build] $*" >&2; }
die() { log "ERROR: $*"; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1 (install it and retry)"; }

need qemu-system-x86_64
need qemu-img
need python3
need curl

mkdir -p "$WORKDIR" "$ROOT_DIR/out"

kill_existing() {
  local pidfile="$WORKDIR/qemu.pid"
  if [ -f "$pidfile" ]; then
    local oldpid
    oldpid=$(cat "$pidfile" 2>/dev/null || true)
    if [ -n "${oldpid:-}" ] && kill -0 "$oldpid" 2>/dev/null; then
      log "killing previous QEMU process (pid $oldpid)"
      kill "$oldpid" 2>/dev/null || true
      sleep 1
      kill -9 "$oldpid" 2>/dev/null || true
    fi
    rm -f "$pidfile"
  fi

  # Also kill any qemu-system-x86_64 still using our VM image (leftover from failed runs)
  if [ -f "$IMAGE" ]; then
    local pids
    pids=$(ps -eo pid,args | awk -v img="$IMAGE" '$0 ~ /qemu-system-x86_64/ && index($0,img){print $1}')
    if [ -n "${pids:-}" ]; then
      log "killing leftover qemu processes using $IMAGE: $pids"
      # shellcheck disable=SC2086
      kill $pids 2>/dev/null || true
      sleep 1
      # shellcheck disable=SC2086
      kill -9 $pids 2>/dev/null || true
    fi
  fi

  # Fallback: kill qemu processes listening on our forwarded SSH port
  if command -v ss >/dev/null 2>&1; then
    local portpid
    portpid=$(ss -ltnp "sport = :$SSH_PORT" 2>/dev/null | sed -n 's/.*pid=\([0-9]\+\).*/\1/p' | head -1)
    if [ -n "${portpid:-}" ] && kill -0 "$portpid" 2>/dev/null; then
      local cmd
      cmd=$(ps -p "$portpid" -o args= 2>/dev/null || true)
      if [[ "$cmd" == *qemu-system-x86_64* ]]; then
        log "killing qemu process on port $SSH_PORT (pid $portpid)"
        kill "$portpid" 2>/dev/null || true
        sleep 1
        kill -9 "$portpid" 2>/dev/null || true
      fi
    fi
  fi
}

make_seed() {
  local seed="$WORKDIR/seed.iso"
  local user_data="$WORKDIR/user-data"
  local meta_data="$WORKDIR/meta-data"
  cat > "$user_data" <<YAML
#cloud-config
preserve_hostname: false
hostname: pp-build
manage_etc_hosts: true
ssh_pwauth: True
disable_root: false
chpasswd:
  list: |
    ${VM_USER}:${VM_PASS}
    root:${VM_PASS}
  expire: False
users:
  - default
  - name: ${VM_USER}
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: false
    plain_text_passwd: ${VM_PASS}
runcmd:
  - [ sh, -lc, 'echo "portablepilot-cloud-init-done" > /var/run/pp-cloud-init-done' ]
YAML
  cat > "$meta_data" <<YAML
instance-id: pp-build-$(date +%s)
local-hostname: pp-build
YAML

  if command -v cloud-localds >/dev/null 2>&1; then
    cloud-localds "$seed" "$user_data" "$meta_data" >/dev/null
  elif command -v genisoimage >/dev/null 2>&1; then
    genisoimage -output "$seed" -volid cidata -joliet -rock "$user_data" "$meta_data" >/dev/null 2>&1
  elif command -v xorrisofs >/dev/null 2>&1; then
    xorrisofs -output "$seed" -volid cidata -joliet -rock "$user_data" "$meta_data" >/dev/null 2>&1
  else
    die "need cloud-localds or genisoimage or xorrisofs to create cloud-init seed ISO"
  fi
  echo "$seed"
}

download_image() {
  local base="$WORKDIR/base.img"
  if [ ! -f "$base" ]; then
    log "downloading cloud image: $IMAGE_URL"
    curl -fL --retry 3 -o "$base.partial" "$IMAGE_URL"
    mv "$base.partial" "$base"
  else
    log "using cached base image: $base"
  fi

  if [ "$REBUILD" = "yes" ] || [ ! -f "$IMAGE" ]; then
    log "creating VM disk from base image"
    cp -f "$base" "$IMAGE"
    qemu-img resize "$IMAGE" "$DISK_SIZE" >/dev/null
  else
    log "reusing existing VM disk: $IMAGE"
  fi
}


run_vm_and_build() {
  local seed="$1"
  local log_file="$WORKDIR/serial.log"
  local pidfile="$WORKDIR/qemu.pid"
  : > "$log_file"

  local accel_mode="tcg"
  if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
    accel_mode="kvm"
  fi

  log "starting QEMU (serial automated, accel=$accel_mode). Log: $log_file"
  log "SSH forward (for manual debug): localhost:$SSH_PORT -> vm:22"

  # Python PTY driver automates the serial console.
  python3 - "$IMAGE" "$seed" "$ROOT_DIR" "$WORKDIR" "$MEM" "$CPUS" "$SSH_PORT" "$VM_USER" "$VM_PASS" "$log_file" "$accel_mode" "$pidfile" <<'PY'
import os, pty, sys, time, selectors, signal, re

(image, seed, root_dir, workdir, mem, cpus, ssh_port, vm_user, vm_pass, log_file,
 accel_mode, pidfile) = sys.argv[1:13]

if accel_mode == 'kvm':
    accel = ['-machine', 'accel=kvm', '-cpu', 'host']
else:
    accel = ['-machine', 'accel=tcg', '-cpu', 'max']

qemu = [
    'qemu-system-x86_64',
    *accel,
    '-m', mem, '-smp', cpus,
    '-drive', f'file={image},format=qcow2,if=virtio',
    '-drive', f'file={seed},format=raw,if=virtio,readonly=on',
    '-netdev', f'user,id=net0,hostfwd=tcp::{ssh_port}-:22',
    '-device', 'virtio-net-pci,netdev=net0',
    '-virtfs', f'local,path={root_dir},mount_tag=hostshare,security_model=mapped-xattr,id=hostshare',
    '-virtfs', f'local,path={workdir},mount_tag=workshare,security_model=mapped-xattr,id=workshare',
    '-nographic',
    '-serial', 'mon:stdio',
    '-display', 'none',
]

master, slave = pty.openpty()
pid = os.fork()
if pid == 0:
    os.close(master)
    os.setsid()
    os.dup2(slave, 0)
    os.dup2(slave, 1)
    os.dup2(slave, 2)
    if slave > 2:
        os.close(slave)
    os.execvp(qemu[0], qemu)

os.close(slave)

# save pid for cleanup
with open(pidfile, 'w') as pf:
    pf.write(str(pid))

buf = b''
logf = open(log_file, 'ab', buffering=0)

def send(s):
    data = s.encode() if isinstance(s, str) else s
    os.write(master, data)

def read_available(timeout=1.0):
    global buf
    end = time.time() + timeout
    sel = selectors.DefaultSelector()
    sel.register(master, selectors.EVENT_READ)
    while time.time() < end:
        ev = sel.select(timeout=max(0.05, end - time.time()))
        if not ev:
            break
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        logf.write(chunk)
        try:
            sys.stdout.buffer.write(chunk)
            sys.stdout.buffer.flush()
        except Exception:
            pass
        # keep buffer bounded
        if len(buf) > 200000:
            buf = buf[-100000:]
    sel.close()
    return buf

def wait_for(patterns, timeout=300, regex=False):
    global buf
    if not regex and isinstance(patterns, (str, bytes)):
        patterns = [patterns]
    end = time.time() + timeout
    while time.time() < end:
        read_available(timeout=2)
        if regex:
            pat = patterns if hasattr(patterns, 'search') else re.compile(patterns)
            m = pat.search(buf)
            if m:
                return m
        else:
            pats = [p.encode() if isinstance(p, str) else p for p in patterns]
            for p in pats:
                if p in buf:
                    return p
        # if process exited
        r, status = os.waitpid(pid, os.WNOHANG)
        if r == pid:
            raise SystemExit(f'QEMU exited unexpectedly (status={status}) while waiting for {patterns!r}')
    raise SystemExit(f'Timeout waiting for {patterns!r}. See {log_file}')

def run_cmd(cmd, timeout=1800, marker='__PP_DONE__'):
    global buf
    token = marker + str(int(time.time()*1000))
    send(cmd + f"; echo {token}:$?\r\n")
    # Wait for marker followed by a real exit-code digit (ignore the echoed literal "$?")
    m = wait_for(re.compile((re.escape(token) + r':(\d+)').encode()), timeout=timeout, regex=True)
    rc = int(m.group(1)) if m else 999
    # trim buffer after the matched marker line
    match_bytes = m.group(0) if m else token.encode()
    idx = buf.find(match_bytes)
    if idx >= 0:
        tail = buf[idx + len(match_bytes):]
        nl = tail.find(b'\n')
        buf = tail[nl+1:] if nl >= 0 else b''
    return rc

try:
    # Boot + login
    wait_for([b'login:', b'pp-build login:'], timeout=600)
    time.sleep(1)
    send('root\r\n')
    wait_for([b'Password:', b'password:'], timeout=120)
    time.sleep(0.5)
    send(vm_pass + '\r\n')
    wait_for([b'$ ', b'# ', b'~$'], timeout=120)
    time.sleep(1)
    send('\r\n')
    read_available(timeout=2)

    # become root for build
    cmds = [
        "set -e",
        "mkdir -p /mnt/host /mnt/work",
        "mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144 hostshare /mnt/host || mount -t 9p -o trans=virtio hostshare /mnt/host",
        "mount -t 9p -o trans=virtio,version=9p2000.L,msize=262144 workshare /mnt/work || mount -t 9p -o trans=virtio workshare /mnt/work || true",
        "rm -rf /var/tmp/portablepilot && mkdir -p /var/tmp/portablepilot",
        "rsync -a --delete --exclude out/ --exclude live-build/chroot --exclude live-build/cache --exclude live-build/.build --exclude live-build/binary* --exclude live-build/source* --exclude 'live-build/*.log' --exclude .git/ /mnt/host/ /var/tmp/portablepilot/",
        "mkdir -p /var/tmp/portablepilot/live-build/auto /var/tmp/portablepilot/live-build/config/package-lists",
        "if [ -f /mnt/host/live-build/auto/config ]; then cp -f /mnt/host/live-build/auto/config /var/tmp/portablepilot/live-build/auto/config; fi",
        "if [ -f /mnt/host/config/portablepilot.list.chroot ]; then cp -f /mnt/host/config/portablepilot.list.chroot /var/tmp/portablepilot/config/portablepilot.list.chroot; fi",
        "apt-get update",
        "DEBIAN_FRONTEND=noninteractive apt-get install -y live-build debootstrap qemu-utils squashfs-tools xorriso syslinux-utils isolinux grub-pc-bin grub-efi-amd64-bin mtools dosfstools rsync ca-certificates curl git",
        "cd /var/tmp/portablepilot && bash ./run.sh --rebuild --no-boot",
        "mkdir -p /mnt/host/out",
        "cp -f /var/tmp/portablepilot/out/portablepilot.iso /mnt/host/out/portablepilot.iso",
        "ls -lh /mnt/host/out/portablepilot.iso",
    ]
    for cmd in cmds:
        print(f'\n[qemu-build] >>> {cmd}\n', flush=True)
        rc = run_cmd(cmd, timeout=7200)
        if rc != 0:
            print(f'\n[qemu-build] COMMAND FAILED rc={rc}: {cmd}\n', flush=True)
            # try to power off cleanly
            send('poweroff\r\n')
            time.sleep(5)
            raise SystemExit(rc)

    print('\n[qemu-build] Build completed successfully.\n', flush=True)
    send('poweroff\r\n')
    # wait for exit
    for _ in range(60):
        r, status = os.waitpid(pid, os.WNOHANG)
        if r == pid:
            break
        read_available(timeout=2)
    else:
        os.kill(pid, signal.SIGTERM)
except SystemExit:
    raise
except Exception as e:
    print(f'[qemu-build] automation error: {e}', file=sys.stderr)
    try:
        os.kill(pid, signal.SIGTERM)
    except Exception:
        pass
    raise
finally:
    try:
        logf.close()
    except Exception:
        pass
    try:
        if os.path.exists(pidfile):
            # only remove if it's our pid
            with open(pidfile) as pf:
                if pf.read().strip() == str(pid):
                    os.unlink(pidfile)
    except Exception:
        pass
PY
}

main() {
  local seed
  kill_existing
  seed=$(make_seed)
  download_image
  run_vm_and_build "$seed"

  if [ -f "$ROOT_DIR/out/portablepilot.iso" ]; then
    log "SUCCESS: $ROOT_DIR/out/portablepilot.iso"
    ls -lh "$ROOT_DIR/out/portablepilot.iso"
  else
    die "build finished but ISO not found at $ROOT_DIR/out/portablepilot.iso (see $WORKDIR/serial.log)"
  fi
}

main "$@"
