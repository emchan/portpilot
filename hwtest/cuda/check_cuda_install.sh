#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.
# Check a CUDA install (best-effort, read-only), the CUDA counterpart of
# ../rocm/check_rocm_install.sh.
# - paths, packages, version, binaries, user groups
# - kernel driver and device nodes (/dev/nvidia*)
# - nvidia-smi sanity (GPU, driver, memory, BAR1)
# - NVIDIA GPU PCIe BAR sizing (Above 4G / Resizable BAR)
#
# Exit codes: 0 = OK, 1 = OK with warnings, 2 = failures found.
# Run as the user who will use CUDA (device permissions matter).

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    [OK] %s\n' "$*"; }
warn() { printf '    [WARN] %s\n' "$*" >&2; }
fail() { printf '    [FAIL] %s\n' "$*" >&2; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

is_wsl() {
  [[ -n "${WSL_DISTRO_NAME:-}" ]] && return 0
  grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null
}

FAILS=0
WARNS=0
FAIL_MESSAGES=()
FAIL_FIXES=()

mark_warn() { WARNS=$((WARNS + 1)); }

# Report a failure and remember a remediation step for the final summary.
record_fail() {
  local msg="$1" fix="${2:-}"
  fail "$msg"
  FAILS=$((FAILS + 1))
  FAIL_MESSAGES+=("$msg")
  FAIL_FIXES+=("$fix")
}

human_size() {
  local n="${1:-}"
  if [[ ! "$n" =~ ^[0-9]+$ ]]; then
    echo "-"
    return 0
  fi
  if (( n >= 1024 * 1024 * 1024 )); then
    awk -v n="$n" 'BEGIN { printf "%.1f GiB", n / 1024 / 1024 / 1024 }'
  elif (( n >= 1024 * 1024 )); then
    awk -v n="$n" 'BEGIN { printf "%.1f MiB", n / 1024 / 1024 }'
  elif (( n >= 1024 )); then
    awk -v n="$n" 'BEGIN { printf "%.1f KiB", n / 1024 }'
  else
    echo "${n} B"
  fi
}

print_header() {
  echo "============================================================"
  echo " CUDA install check"
  echo "============================================================"
}

check_os() {
  log "OS"
  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    ok "PRETTY_NAME=${PRETTY_NAME:-unknown}"
    ok "VERSION_CODENAME=${VERSION_CODENAME:-unknown}"
  else
    warn "/etc/os-release not found"
    mark_warn
  fi
  if [[ "${CUDA_CHECK_SKIP_KERNEL:-0}" != "1" ]]; then
    ok "Kernel: $(uname -r 2>&1 || true)"
  fi
  if [[ -d /proc/driver/nvidia ]]; then
    info "NVIDIA kernel driver interface present (/proc/driver/nvidia)."
  fi
}

check_paths() {
  log "CUDA paths"
  # The NVIDIA runfile/apt repo installs under /usr/local/cuda; the distro
  # packages (nvidia-cuda-toolkit on Ubuntu/Debian) install into /usr instead.
  local toolkit="" d
  for d in "${CUDA_HOME:-}" /usr/local/cuda /opt/cuda /usr; do
    [[ -n "$d" ]] || continue
    if [[ -e "$d/include/cuda_runtime.h" ]]; then
      toolkit="$d"
      break
    fi
  done
  if [[ -n "$toolkit" ]]; then
    if [[ "$toolkit" == "/usr" ]]; then
      ok "CUDA toolkit at /usr (distro package: /usr/include/cuda_runtime.h)"
    else
      ok "$toolkit exists -> $(readlink -f "$toolkit" 2>/dev/null || echo '?')"
    fi
  else
    record_fail "CUDA toolkit not found (no cuda_runtime.h under /usr/local/cuda, /opt/cuda or /usr)" \
      "Install the CUDA toolkit: sudo bash ./install_cuda.sh (or apt install nvidia-cuda-toolkit)"
  fi

  if [[ -n "${CUDA_HOME:-}" ]]; then
    ok "CUDA_HOME=${CUDA_HOME}"
  else
    info "CUDA_HOME not set (usually not required)"
  fi

  if have_cmd nvcc; then
    ok "nvcc: $(command -v nvcc)"
  else
    record_fail "nvcc not found in PATH" "Install the CUDA toolkit or add /usr/local/cuda/bin to PATH"
  fi
}

check_packages() {
  log "CUDA / NVIDIA packages (dpkg)"
  if ! have_cmd dpkg-query; then
    warn "dpkg-query not found; cannot list packages"
    mark_warn
    return 0
  fi
  local pkgs count
  pkgs="$(dpkg-query -W -f='${Package} ${Status}\n' 2>/dev/null \
    | awk '$4=="installed" {print $1}' \
    | grep -E '^(cuda|nvidia)' || true)"
  count="$(printf '%s\n' "$pkgs" | grep -c . || true)"
  if [[ "${count}" -gt 0 ]]; then
    ok "Installed CUDA/NVIDIA packages: ${count}"
    printf '%s\n' "$pkgs" | sed -n '1,8p' | sed 's/^/        /'
    if [[ "${count}" -gt 8 ]]; then
      info "... ($((count - 8)) more)"
    fi
  else
    warn "No CUDA/NVIDIA packages found via dpkg"
    mark_warn
  fi
}

check_binaries() {
  log "Key binaries"
  local b
  for b in nvidia-smi nvcc; do
    if have_cmd "$b"; then
      ok "$b: $(command -v "$b")"
    else
      record_fail "$b not found in PATH" "Install the NVIDIA driver/CUDA toolkit (sudo bash ./install_cuda.sh)"
    fi
  done
}

check_cuda_version() {
  log "CUDA version"
  local v=""
  if have_cmd nvcc; then
    v="$(nvcc --version 2>/dev/null | sed -n 's/.*release \([0-9][0-9.]*\).*/\1/p' | head -n1)"
  fi
  if [[ -z "$v" && -r /usr/local/cuda/version.json ]]; then
    v="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' /usr/local/cuda/version.json | head -n1)"
  fi
  if [[ -n "$v" ]]; then
    ok "CUDA version: ${v}"
  else
    warn "Could not determine CUDA version"
    mark_warn
  fi
}

check_kernel_driver() {
  log "Kernel driver"
  if is_wsl; then
    # WSL2 does not load the Linux nvidia module or create /dev/nvidia*; the
    # GPU is passed through /dev/dxg and the Windows driver stub.
    if [[ -e /dev/dxg ]]; then
      ok "/dev/dxg present (WSL2 GPU passthrough)"
    else
      warn "/dev/dxg missing (GPU passthrough not available)"
      mark_warn
    fi
    if [[ -e /usr/lib/wsl/lib/libcuda.so.1 ]]; then
      ok "WSL CUDA driver stub present (/usr/lib/wsl/lib/libcuda.so.1)"
    else
      warn "WSL CUDA driver stub not found (/usr/lib/wsl/lib/libcuda.so.1)"
      mark_warn
    fi
    info "Under WSL2 the nvidia kernel module and /dev/nvidia* nodes are not used."
    return 0
  fi

  if [[ -d /sys/module/nvidia ]]; then
    ok "nvidia kernel module is loaded"
  else
    warn "nvidia kernel module not loaded (check 'dmesg | grep -i nvidia' and 'modprobe nvidia')"
    mark_warn
  fi

  local missing=0 node
  for node in /dev/nvidiactl /dev/nvidia0 /dev/nvidia-uvm; do
    if [[ -e "$node" ]]; then
      ok "device node present: ${node}"
    else
      warn "device node missing: ${node}"
      missing=1
    fi
  done
  if [[ "$missing" -eq 1 ]]; then
    record_fail "One or more NVIDIA device nodes are missing" "Load the driver (sudo modprobe nvidia nvidia_uvm) or reboot; check 'dmesg | grep -i nvidia'"
  fi
}

check_devices() {
  log "Device permissions"
  local node
  for node in /dev/nvidiactl /dev/nvidia0; do
    [[ -e "$node" ]] || continue
    ok "${node}: $(ls -l "$node" 2>/dev/null | awk '{print $1, $3, $4}')"
    if [[ -r "$node" && -w "$node" ]]; then
      ok "${node} is accessible by $(id -un 2>/dev/null || echo "current user")"
    else
      warn "${node} not accessible by $(id -un 2>/dev/null || echo "current user") (add user to 'video' group)"
      mark_warn
    fi
  done
}

check_groups() {
  log "User groups (video/render)"
  ok "Current user: $(id -un 2>&1 || true)"
  if id -nG 2>&1 | tr ' ' '\n' | grep -qx 'video'; then
    ok "User is in 'video' group"
  else
    warn "User is NOT in 'video' group (may cause permission/device access issues)"
    mark_warn
  fi
  if id -nG 2>&1 | tr ' ' '\n' | grep -qx 'render'; then
    ok "User is in 'render' group"
  else
    info "User is not in 'render' group (only needed for some DRM nodes)"
  fi
}

run_nvidia_smi() {
  log "nvidia-smi sanity"
  if ! have_cmd nvidia-smi; then
    record_fail "nvidia-smi missing; cannot query the GPU" "Install the NVIDIA driver (sudo bash ./install_cuda.sh or ubuntu-drivers autoinstall)"
    return 0
  fi

  local out rc
  rc=0
  out="$(nvidia-smi 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    record_fail "nvidia-smi exited non-zero (rc=$rc)" "Check the driver ('dmesg | grep -i nvidia') and that the GPU is present (lspci)"
    printf '%s\n' "$out" | sed -n '1,20p' | sed 's/^/        /'
    return 0
  fi

  printf '%s\n' "$out" | sed -n '1,15p' | sed 's/^/    /'
  local drv cuda_ver
  drv="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader 2>/dev/null | head -n1 || true)"
  cuda_ver="$(printf '%s\n' "$out" | sed -n 's/.*CUDA Version: \([0-9.]*\).*/\1/p' | head -n1)"
  [[ -n "$drv" ]] && ok "Driver version: ${drv}"
  [[ -n "$cuda_ver" ]] && ok "Driver-reported CUDA version: ${cuda_ver}"

  local bar1
  bar1="$(nvidia-smi -q 2>/dev/null | awk '/BAR1 Memory Usage/{f=1} f && /Total/{print $3, $4; exit}')"
  if [[ -n "$bar1" ]]; then
    ok "BAR1 (VRAM aperture) memory: ${bar1}"
  fi
}

check_bar() {
  log "NVIDIA GPU BAR sizing (read-only)"
  if is_wsl; then
    info "PCI BAR sizing is managed by the Windows host under WSL2; skipping."
    return 0
  fi
  local base="/sys/bus/pci/devices"
  local d found=0
  for d in "$base"/*; do
    [[ -r "$d/vendor" && -r "$d/class" ]] || continue
    [[ "$(cat "$d/vendor" 2>/dev/null || true)" == "0x10de" ]] || continue
    [[ "$(cat "$d/class" 2>/dev/null || true)" == 0x03* ]] || continue

    found=1
    local bdf bar0_start="" bar0_end="" bar0_size="" bar1_start="" bar1_end="" bar1_size=""
    local above4g="no" resize="-"
    bdf="$(basename "$d")"
    if [[ -r "$d/resource" ]]; then
      {
        read -r bar0_start bar0_end _ || true
        read -r _ _ _ || true
        read -r bar1_start bar1_end _ || true
      } < "$d/resource"
      [[ -n "${bar0_start:-}" && -n "${bar0_end:-}" ]] && bar0_size=$(( bar0_end - bar0_start + 1 ))
      [[ -n "${bar1_start:-}" && -n "${bar1_end:-}" ]] && bar1_size=$(( bar1_end - bar1_start + 1 ))
    fi
    if [[ -n "${bar1_start:-}" ]]; then
      if (( bar1_start > 0xFFFFFFFF )); then
        above4g="yes"
      fi
    fi
    if [[ -e "$d/resource1_resize" ]]; then
      resize="$(cat "$d/resource1_resize" 2>/dev/null || echo present)"
    fi

    ok "${bdf}: BAR0=$(human_size "${bar0_size:-}") BAR1(VRAM aperture)=$(human_size "${bar1_size:-}") BAR1 above 4G=${above4g} resizable BAR1=${resize}"
    if [[ "$resize" == "-" ]]; then
      info "  No resizable-BAR capability exposed; Above 4G Decoding may still help with a large BAR1."
    else
      info "  Resizable BAR is available; enable it in BIOS for the full VRAM aperture."
    fi
  done

  if [[ "$found" -eq 0 ]]; then
    warn "No NVIDIA display device (vendor 0x10de, class 0x03xxxx) found"
    mark_warn
  fi
}

summary() {
  log "Summary"
  echo "  Failures: ${FAILS}"
  echo "  Warnings: ${WARNS}"
  if [[ "${FAILS}" -gt 0 ]]; then
    echo ""
    echo "  Failed checks and remediation:"
    local i n=1 msg fix
    local -A seen=()
    for i in "${!FAIL_MESSAGES[@]}"; do
      msg="${FAIL_MESSAGES[$i]}"
      if [[ -n "${seen[$msg]:-}" ]]; then
        continue
      fi
      seen[$msg]=1
      echo "    ${n}) ${msg}"
      fix="${FAIL_FIXES[$i]:-}"
      if [[ -n "$fix" ]]; then
        echo "       Fix: ${fix}"
      fi
      n=$((n + 1))
    done
    echo ""
    echo "Result: NOT OK (fix failures above)"
    return 2
  fi
  if [[ "${WARNS}" -gt 0 ]]; then
    echo "Result: OK with warnings (review warnings above)"
    return 1
  fi
  echo "Result: OK (basic CUDA checks passed)"
  return 0
}

main() {
  echo 'WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.' >&2
  print_header
  check_os
  check_paths
  check_packages
  check_binaries
  check_cuda_version
  check_kernel_driver
  check_devices
  check_groups
  run_nvidia_smi
  check_bar
  summary
}

main "$@"
