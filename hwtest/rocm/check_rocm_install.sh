#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.
# Check a ROCm install (best-effort, read-only).
# - paths, packages, version, binaries, user groups
# - kernel driver and device nodes (/dev/kfd, /dev/dri/renderD*)
# - rocminfo / rocm-smi sanity
# - AMD GPU BAR sizing, APU/iGPU aware (see the Radeon 780M BAR0 known limitation)
#
# Exit codes: 0 = OK, 1 = OK with warnings, 2 = failures found.
# Run as root (sudo) for the BAR/VRAM checks; everything else works as a user.

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    [OK] %s\n' "$*"; }
warn() { printf '    [WARN] %s\n' "$*" >&2; }
fail() { printf '    [FAIL] %s\n' "$*" >&2; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

FAILS=0
WARNS=0
FAIL_MESSAGES=()
FAIL_FIXES=()

mark_fail() { FAILS=$((FAILS + 1)); }
mark_warn() { WARNS=$((WARNS + 1)); }

# Report a failure and remember a remediation step for the final summary.
record_fail() {
  local msg="$1" fix="${2:-}"
  fail "$msg"
  mark_fail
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

# Return 0 if this machine looks like an AMD APU with integrated graphics
# (e.g. Radeon 780M). On these iGPUs, IP discovery reports the UMA frame buffer
# as VRAM, which is normally larger than the fixed BAR0 aperture (often 256 MiB),
# so "Bar size smaller than needed for binary header" can appear no matter how
# the BIOS is configured. This is a known amd-ip-discovery limitation.
# Override with ASSUME_APU_IGPU=yes|no.
is_apu_igpu() {
  case "${ASSUME_APU_IGPU:-}" in
    y|yes|1|true) return 0 ;;
    n|no|0|false) return 1 ;;
  esac
  grep -qi 'AuthenticAMD' /proc/cpuinfo 2>/dev/null || return 1
  grep -qiE 'Radeon|APU' /proc/cpuinfo 2>/dev/null
}

print_header() {
  echo "============================================================"
  echo " ROCm install check"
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
  # install_rocm.sh already prints the kernel at the start, so it sets
  # ROCM_CHECK_SKIP_KERNEL=1 when invoking this check to avoid printing it twice.
  if [[ "${ROCM_CHECK_SKIP_KERNEL:-0}" != "1" ]]; then
    ok "Kernel: $(uname -r 2>&1 || true)"
  fi
  if is_apu_igpu; then
    info "AMD APU/iGPU detected (integrated graphics)."
  fi
}

check_paths() {
  log "ROCm paths"
  if [[ -d /opt/rocm ]]; then
    ok "/opt/rocm exists"
  else
    record_fail "/opt/rocm not found" "Install ROCm first: sudo bash ./install_rocm.sh (or apt install rocm)"
  fi

  if [[ -e /opt/rocm/bin ]]; then
    ok "/opt/rocm/bin present"
  else
    warn "/opt/rocm/bin missing"
    mark_warn
  fi

  if [[ -n "${ROCM_PATH:-}" ]]; then
    ok "ROCM_PATH=${ROCM_PATH}"
  else
    info "ROCM_PATH not set (often not required if defaults are used)"
  fi

  if [[ -n "${PATH:-}" ]] && echo ":${PATH}:" | grep -q ':/opt/rocm/bin:'; then
    ok "/opt/rocm/bin is in PATH"
  else
    info "/opt/rocm/bin not in PATH (use /opt/rocm/bin/<tool> or export PATH)"
  fi
}

check_packages() {
  log "ROCm packages (dpkg)"
  if ! have_cmd dpkg-query; then
    warn "dpkg-query not found; cannot list packages"
    mark_warn
    return 0
  fi
  local pkgs count
  pkgs="$(dpkg-query -W -f='${Package} ${Status}\n' 2>/dev/null \
    | awk '$4=="installed" {print $1}' \
    | grep -E '^(amdrocm|rocm)' || true)"
  count="$(printf '%s\n' "$pkgs" | grep -c . || true)"
  if [[ "${count}" -gt 0 ]]; then
    ok "Installed ROCm-related packages: ${count}"
    printf '%s\n' "$pkgs" | sed -n '1,8p' | sed 's/^/        /'
    if [[ "${count}" -gt 8 ]]; then
      info "... ($((count - 8)) more)"
    fi
  else
    warn "No ROCm-related packages found via dpkg"
    mark_warn
  fi
}

check_binaries() {
  log "Key binaries"
  local bins=(rocminfo rocm-smi)
  local b
  for b in "${bins[@]}"; do
    if have_cmd "$b"; then
      ok "$b: $(command -v "$b")"
    else
      record_fail "$b not found in PATH" "Install ROCm packages (sudo bash ./install_rocm.sh) or add /opt/rocm/bin to PATH"
    fi
  done

  # Optional newer tools
  if have_cmd amd-smi; then
    ok "amd-smi: $(command -v amd-smi) (optional/modern)"
  else
    info "amd-smi not found (optional on some installs)"
  fi

  if have_cmd hipconfig; then
    ok "hipconfig: $(command -v hipconfig)"
  else
    info "hipconfig not found (optional depending on install)"
  fi
}

check_bandwidth_tools() {
  log "Bandwidth test tools (optional)"
  local found=0 b pkg

  for b in rocBandwidthTest rocbandwidthtest; do
    if have_cmd "$b"; then
      ok "$b: $(command -v "$b")"
      found=1
    fi
  done
  if [[ -x /opt/rocm/bin/rocBandwidthTest ]]; then
    ok "rocBandwidthTest: /opt/rocm/bin/rocBandwidthTest"
    found=1
  fi

  for b in babelstream BabelStream hip-stream; do
    if have_cmd "$b"; then
      ok "$b: $(command -v "$b")"
      found=1
    fi
  done

  for pkg in rocbandwidthtest rocm-bandwidth-test; do
    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
      ok "package installed: ${pkg}"
      found=1
    fi
  done

  if [[ "$found" -eq 0 ]]; then
    info "rocBandwidthTest and BabelStream not found"
    info "  install: sudo bash ./install_bandwidth_package.sh"
    info "  or build BabelStream: https://github.com/UoB-HPC/BabelStream"
  fi
}

check_rocm_version() {
  log "ROCm version"
  local v=""
  if [[ -r /opt/rocm/.info/version ]]; then
    v="$(tr -d '[:space:]' < /opt/rocm/.info/version 2>/dev/null || true)"
  fi
  if [[ -z "$v" ]] && have_cmd hipconfig; then
    v="$(hipconfig --version 2>/dev/null | tr -d '[:space:]' || true)"
  fi
  if [[ -n "$v" ]]; then
    ok "ROCm version: ${v}"
  else
    warn "Could not determine ROCm version"
    mark_warn
  fi
}

check_kernel_driver() {
  log "Kernel driver"
  if [[ -d /sys/module/amdgpu ]]; then
    ok "amdgpu kernel module is loaded"
  else
    warn "amdgpu kernel module not loaded (check 'dmesg | grep amdgpu' and 'modprobe amdgpu')"
    mark_warn
  fi
  if [[ -e /dev/kfd ]]; then
    ok "KFD compute interface present (/dev/kfd)"
  else
    warn "KFD compute interface missing (/dev/kfd) - ROCm needs it"
    mark_warn
  fi
}

check_devices() {
  log "Device nodes"
  if [[ -e /dev/kfd ]]; then
    ok "/dev/kfd: $(ls -l /dev/kfd 2>/dev/null | awk '{print $1, $3, $4}')"
    if [[ -r /dev/kfd && -w /dev/kfd ]]; then
      ok "/dev/kfd is accessible by $(id -un 2>/dev/null || echo "current user")"
    else
      warn "/dev/kfd not accessible by $(id -un 2>/dev/null || echo "current user") (add user to 'render' group)"
      mark_warn
    fi
  else
    record_fail "/dev/kfd missing" "Load the amdgpu/kfd driver (sudo modprobe amdgpu) or reboot; check 'dmesg | grep -i kfd'"
  fi

  local nodes=(/dev/dri/renderD*)
  if [[ -e "${nodes[0]}" ]]; then
    ok "DRM render node(s): ${nodes[*]}"
    if [[ -r "${nodes[0]}" && -w "${nodes[0]}" ]]; then
      ok "${nodes[0]} is accessible by $(id -un 2>/dev/null || echo "current user")"
    else
      warn "${nodes[0]} not accessible by $(id -un 2>/dev/null || echo "current user") (add user to 'render' group)"
      mark_warn
    fi
  else
    warn "No /dev/dri/renderD* nodes found"
    mark_warn
  fi
}

check_groups() {
  log "User groups (video/render)"
  local user_name
  user_name="$(id -un 2>&1 || true)"
  ok "Current user: ${user_name}"
  if id -nG 2>&1 | tr ' ' '\n' | grep -qx 'video'; then
    ok "User is in 'video' group"
  else
    warn "User is NOT in 'video' group (may cause permission/device access issues)"
    mark_warn
  fi
  if id -nG 2>&1 | tr ' ' '\n' | grep -qx 'render'; then
    ok "User is in 'render' group"
  else
    warn "User is NOT in 'render' group (may cause permission/device access issues)"
    mark_warn
  fi
}

run_rocminfo() {
  log "rocminfo sanity"
  if ! have_cmd rocminfo; then
    record_fail "rocminfo missing; cannot run sanity check" "Install ROCm packages (sudo bash ./install_rocm.sh) or add /opt/rocm/bin to PATH"
    return 0
  fi

  local out rc
  out="$(rocminfo 2>&1)"; rc=$?
  if [[ $rc -ne 0 ]]; then
    record_fail "rocminfo exited non-zero (rc=$rc)" "Check '/dev/kfd' permissions and the amdgpu driver ('dmesg | grep -i amdgpu')"
    echo "$out" | sed -n '1,40p'
    return 0
  fi

  if echo "$out" | grep -qi 'HSA Agents'; then
    ok "rocminfo produced HSA Agents output"
  else
    warn "rocminfo output did not look like expected (no 'HSA Agents' found)"
    mark_warn
  fi

  local gpu_count
  gpu_count="$(echo "$out" | awk '/^[[:space:]]*Device Type:[[:space:]]*/{print $NF}' | grep -c '^GPU$' || true)"
  if [[ "${gpu_count}" =~ ^[0-9]+$ && "${gpu_count}" -ge 1 ]]; then
    ok "Detected GPU agent(s): ${gpu_count}"
  else
    warn "No GPU agents detected by rocminfo (Device Type: GPU count=${gpu_count:-0})"
    mark_warn
  fi

  local targets
  targets="$(echo "$out" | grep -Eo 'gfx[0-9a-f]+' | sort -u | tr '\n' ' ' || true)"
  if [[ -n "$targets" ]]; then
    ok "GPU ISA target(s): ${targets% }"
  fi

  if echo "$out" | grep -qi 'ROCk module is loaded'; then
    ok "ROCK kernel module reported as loaded"
  else
    warn "Could not confirm 'ROCk module is loaded' in rocminfo output"
    mark_warn
  fi
}

run_rocm_smi() {
  log "rocm-smi sanity (quick)"
  if ! have_cmd rocm-smi; then
    warn "rocm-smi not found; skipping"
    mark_warn
    return 0
  fi
  local out rc
  out="$(rocm-smi 2>&1)"; rc=$?
  if [[ $rc -ne 0 ]]; then
    warn "rocm-smi exited non-zero (rc=$rc) (may be deprecated/driver issue)"
    mark_warn
    echo "$out" | sed -n '1,30p'
    return 0
  fi
  if echo "$out" | grep -qi 'GPU'; then
    ok "rocm-smi ran and printed GPU-related output"
  else
    warn "rocm-smi ran but output did not obviously list GPUs"
    mark_warn
  fi
}

check_bar() {
  log "AMD GPU BAR sizing (read-only)"
  local apu=0
  is_apu_igpu && apu=1

  local base="${PCI_SYSFS_DIR:-/sys/bus/pci/devices}"
  local d found=0
  for d in "$base"/*; do
    [[ -r "$d/vendor" && -r "$d/class" ]] || continue
    [[ "$(cat "$d/vendor" 2>/dev/null || true)" == "0x1002" ]] || continue
    [[ "$(cat "$d/class" 2>/dev/null || true)" == 0x03* ]] || continue

    found=1
    local bdf bar0_start="" bar0_end="" bar0_size="" above4g="no" resize="-"
    bdf="$(basename "$d")"
    if [[ -r "$d/resource" ]]; then
      read -r bar0_start bar0_end _ < "$d/resource" || true
      if [[ -n "${bar0_start:-}" && -n "${bar0_end:-}" ]]; then
        bar0_size=$(( bar0_end - bar0_start + 1 ))
      fi
    fi
    if [[ -n "${bar0_start:-}" ]] && (( bar0_start > 0xFFFFFFFF )); then
      above4g="yes"
    fi
    if [[ -e "$d/resource0_resize" ]]; then
      resize="$(cat "$d/resource0_resize" 2>/dev/null || echo present)"
    fi
    ok "${bdf}: BAR0=$(human_size "${bar0_size}") start=${bar0_start:-?} above4G=${above4g} resizableBAR=${resize}"

    if [[ ! -r "$d/resource5" ]]; then
      info "BAR5 not readable as $(id -un 2>/dev/null || echo "current user"); run as root (sudo $0) for VRAM/BAR-size evaluation"
      continue
    fi

    local vram_mb required
    vram_mb="$(dd if="$d/resource5" bs=1 skip=$((0x378c)) count=4 status=none 2>/dev/null \
      | od -An -tu4 | tr -d '[:space:]')"
    if [[ ! "${vram_mb:-}" =~ ^[0-9]+$ || "${vram_mb}" == "4294967295" ]]; then
      warn "${bdf}: could not read VRAM size from BAR5"
      mark_warn
      continue
    fi

    required=$(( vram_mb * 1024 * 1024 - 65536 + 12 ))
    info "VRAM reported by BAR5: ${vram_mb} MiB; BAR0 required by IP discovery: $(human_size "$required")"

    if [[ -n "${bar0_size:-}" ]] && (( bar0_size < required )); then
      if [[ "$apu" -eq 1 ]]; then
        warn "${bdf}: BAR0 smaller than IP discovery needs - known APU/iGPU limitation."
        info "  The iGPU reports its UMA frame buffer as VRAM; the fixed BAR0 aperture"
        info "  cannot grow to match it, and BIOS Resizable BAR does not apply to iGPUs."
        info "  AMD notes installation can still succeed. If rocminfo lists the GPU,"
        info "  continue with FALLBACK_GENERIC_ROCM=yes or amdgpu-install --gfxversion=<target>."
        mark_warn
      else
        record_fail "${bdf}: BAR0 smaller than IP discovery needs (have $(human_size "$bar0_size"), need $(human_size "$required"))" \
          "Enable Above 4G Decoding and Resizable BAR, disable CSM in BIOS/UEFI, reboot, then re-run"
        info "  Check Above 4G Decoding / Resizable BAR / CSM in BIOS/UEFI."
      fi
    else
      ok "${bdf}: BAR0 is large enough for IP discovery"
    fi
  done

  if [[ "$found" -eq 0 ]]; then
    warn "No AMD display device (vendor 0x1002, class 0x03xxxx) found"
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
  echo "Result: OK (basic ROCm checks passed)"
  return 0
}

main() {
  echo 'WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.' >&2
  print_header
  check_os
  check_paths
  check_packages
  check_binaries
  check_bandwidth_tools
  check_rocm_version
  check_kernel_driver
  check_devices
  check_groups
  run_rocminfo
  run_rocm_smi
  check_bar
  summary
}

main "$@"
