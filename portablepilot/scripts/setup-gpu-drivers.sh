#!/usr/bin/env bash
set -euo pipefail

# PortablePilot GPU detection / driver setup.
# Runs on boot. Prefers pre-baked/local packages (offline-safe).

LOG_TAG="portablepilot-gpu"
log() { echo "[$LOG_TAG] $*" >&2; logger -t "$LOG_TAG" -- "$*" || true; }

has_pci() { command -v lspci >/dev/null 2>&1; }

detect_vendors() {
  has_pci || { log "lspci not found; skipping detection"; return 0; }
  lspci -Dnnd ::03xx 2>/dev/null | awk '{print $3}' | cut -d: -f1 | tr 'A-F' 'a-f' | sort -u
}

install_nvidia() {
  log "NVIDIA GPU detected"
  if command -v nvidia-smi >/dev/null 2>&1; then
    log "NVIDIA driver already present"
    return 0
  fi

  # Prefer local/offline repo or cached debs on persist
  if [ -d /persist/cache/apt/archives ] && ls /persist/cache/apt/archives/nvidia-driver-* >/dev/null 2>&1; then
    log "installing NVIDIA driver from local apt cache"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends nvidia-driver-535 || \
      log "WARNING: NVIDIA driver install failed; falling back to nouveau/modeset"
  elif command -v ubuntu-drivers >/dev/null 2>&1; then
    log "installing NVIDIA driver via ubuntu-drivers (may need network)"
    ubuntu-drivers install --no-oem || log "WARNING: ubuntu-drivers install failed"
  else
    log "no NVIDIA installer available; using nouveau/modeset"
  fi
}

install_amd() {
  log "AMD GPU detected (amdgpu/mesa expected pre-baked)"
  modprobe amdgpu 2>/dev/null || true
}

install_intel() {
  log "Intel GPU detected (i915/mesa expected pre-baked)"
  modprobe i915 2>/dev/null || true
}

main() {
  local vendors
  vendors=$(detect_vendors || true)
  log "GPU vendors: ${vendors:-none}"

  if echo "$vendors" | grep -q '^10de$'; then
    install_nvidia
  fi
  if echo "$vendors" | grep -q '^1002$'; then
    install_amd
  fi
  if echo "$vendors" | grep -q '^8086$'; then
    install_intel
  fi

  # QEMU/VirtualBox/others: no-op (modesetting/virtio already in kernel/mesa)
  log "gpu setup complete"
}

main "$@"
