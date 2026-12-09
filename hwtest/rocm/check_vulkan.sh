#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.
# Check Vulkan capability (best-effort, read-only).
# - AMD GPU presence and DRM device nodes
# - Vulkan loader and driver packages
# - Vulkan ICD manifests and the driver libraries they reference
# - Environment overrides (VK_ICD_FILENAMES / VK_DRIVER_FILES)
# - vulkaninfo summary output (device name, type, API version, driver)
#
# Exit codes: 0 = OK, 1 = OK with warnings, 2 = failures found.
# No root required, but running as the user who will use Vulkan is best
# (device permissions matter).

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    [OK] %s\n' "$*"; }
warn() { printf '    [WARN] %s\n' "$*" >&2; }
fail() { printf '    [FAIL] %s\n' "$*" >&2; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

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

print_header() {
  echo "============================================================"
  echo " Vulkan capability check"
  echo "============================================================"
}

check_gpu() {
  log "AMD GPU (lspci)"
  local found=0
  if have_cmd lspci; then
    local out
    out="$(lspci -nn 2>/dev/null | grep -Ei 'vga|3d|display' || true)"
    if [[ -n "$out" ]]; then
      found=1
      printf '%s\n' "$out" | sed 's/^/    /'
    fi
  else
    warn "lspci not found; install pciutils for GPU listing"
    mark_warn
  fi
  if [[ "$found" -eq 0 ]]; then
    warn "No display/3D PCI device found"
    mark_warn
  fi
  if grep -qi 'AuthenticAMD' /proc/cpuinfo 2>/dev/null && grep -qiE 'Radeon|APU' /proc/cpuinfo 2>/dev/null; then
    info "AMD APU/iGPU detected (integrated graphics)."
  fi
}

check_kernel_driver() {
  log "Kernel driver"
  if [[ -d /sys/module/amdgpu ]]; then
    ok "amdgpu kernel module is loaded"
  else
    warn "amdgpu kernel module not loaded (check 'dmesg | grep -i amdgpu' and 'modprobe amdgpu')"
    mark_warn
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
    record_fail "No /dev/dri/renderD* device nodes" "Load the amdgpu driver or reboot; check 'dmesg | grep -i amdgpu'"
  fi
}

check_loader() {
  log "Vulkan loader"
  local lib
  lib="$(ldconfig -p 2>/dev/null | awk '/libvulkan\.so\.1 /{print $NF; exit}' || true)"
  if [[ -n "$lib" ]]; then
    ok "libvulkan.so.1: ${lib}"
  else
    record_fail "Vulkan loader (libvulkan.so.1) not found" "Install it: sudo apt install libvulkan1"
  fi

  local pkg
  for pkg in libvulkan1; do
    if dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null | grep -q 'install ok installed'; then
      ok "${pkg} installed ($(dpkg-query -W -f='${Version}' "${pkg}" 2>/dev/null || echo '?'))"
    else
      record_fail "${pkg} not installed" "sudo apt install ${pkg}"
    fi
  done
}

check_driver_packages() {
  log "Vulkan driver packages"
  local pkg
  for pkg in mesa-vulkan-drivers; do
    if dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null | grep -q 'install ok installed'; then
      ok "${pkg} installed ($(dpkg-query -W -f='${Version}' "${pkg}" 2>/dev/null || echo '?'))"
    else
      record_fail "${pkg} not installed" "sudo apt install ${pkg}"
    fi
  done

  if dpkg-query -W -f='${Status}' amdvlk 2>/dev/null | grep -q 'install ok installed'; then
    ok "amdvlk installed (optional AMD Vulkan driver)"
  elif dpkg-query -W -f='${Status}' vulkan-radeon 2>/dev/null | grep -q 'install ok installed'; then
    ok "vulkan-radeon installed (optional)"
  else
    info "amdvlk/vulkan-radeon not installed (optional; mesa RADV is the default)"
  fi
}

# Resolve an ICD library_path entry: absolute paths are checked directly,
# bare sonames (common in Mesa manifests) are looked up with ldconfig.
resolve_icd_lib() {
  local lib="$1" found
  if [[ "$lib" == /* ]]; then
    if [[ -e "$lib" ]]; then
      printf '%s\n' "$lib"
      return 0
    fi
    return 1
  fi
  found="$(ldconfig -p 2>/dev/null | awk -v n="$lib" '$1 == n {print $NF; exit}')"
  if [[ -n "$found" ]]; then
    printf '%s\n' "$found"
    return 0
  fi
  return 1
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

check_icd() {
  log "Vulkan ICD manifests"
  local dirs=(/usr/share/vulkan/icd.d /etc/vulkan/icd.d)
  local d f found=0 amd=0 lib resolved
  for d in "${dirs[@]}"; do
    for f in "$d"/*.json; do
      [[ -e "$f" ]] || continue
      found=1
      ok "ICD: ${f}"
      lib="$(sed -n 's/.*"library_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" | head -n1)"
      if [[ -n "$lib" ]]; then
        if resolved="$(resolve_icd_lib "$lib")"; then
          ok "  driver library: ${lib} -> ${resolved}"
        elif grep -qiE 'radeon|amd' "$f"; then
          record_fail "ICD driver library missing: ${lib} (referenced by ${f})" "Reinstall the driver: sudo apt install --reinstall mesa-vulkan-drivers"
        else
          warn "  ICD driver library not found: ${lib} (${f})"
          mark_warn
        fi
      else
        warn "  no library_path found in ${f}"
        mark_warn
      fi
      if grep -qiE 'radeon|amd' "$f"; then
        amd=1
      fi
    done
  done

  if [[ "$found" -eq 0 ]]; then
    record_fail "No Vulkan ICD manifests found" "Install a driver: sudo apt install mesa-vulkan-drivers"
  elif [[ "$amd" -eq 0 ]]; then
    warn "No AMD Vulkan ICD manifest found (only other vendors?)"
    mark_warn
  else
    ok "AMD Vulkan ICD manifest present"
  fi
}

check_env() {
  log "Vulkan environment overrides"
  local v
  for v in VK_ICD_FILENAMES VK_DRIVER_FILES VK_ADD_DRIVER_FILES; do
    if [[ -n "${!v:-}" ]]; then
      warn "${v}=${!v} (overrides which driver the loader uses)"
      mark_warn
    else
      info "${v} not set"
    fi
  done
  if [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
    info "Graphical session: DISPLAY=${DISPLAY:-} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-}"
  else
    info "No DISPLAY/WAYLAND_DISPLAY set (headless compute is still fine)"
  fi
}

check_vulkaninfo() {
  log "vulkaninfo (capability summary)"
  if ! have_cmd vulkaninfo; then
    warn "vulkaninfo not found; install vulkan-tools for a full capability check"
    info "  sudo apt install vulkan-tools"
    mark_warn
    return 0
  fi

  local out rc
  rc=0
  out="$(vulkaninfo --summary 2>&1)" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    record_fail "vulkaninfo --summary failed (rc=$rc)" "Check /dev/dri permissions and the amdgpu driver; reinstall mesa-vulkan-drivers"
    printf '%s\n' "$out" | sed -n '1,25p' | sed 's/^/        /'
    return 0
  fi

  local inst
  inst="$(printf '%s\n' "$out" | sed -n 's/^Vulkan Instance Version:[[:space:]]*//p' | head -n1)"
  if [[ -n "$inst" ]]; then
    ok "Vulkan instance version: ${inst}"
  fi

  local dev_count
  dev_count="$(printf '%s\n' "$out" | grep -cE '^GPU[0-9]+:' || true)"
  if [[ "${dev_count:-0}" -ge 1 ]]; then
    ok "Vulkan physical device(s): ${dev_count}"
    printf '%s\n' "$out" \
      | awk '/^GPU[0-9]+:/{inblk=1} inblk && /(apiVersion|driverVersion|vendorID|deviceID|deviceType|deviceName|driverName|driverInfo)/{print "        " $0}' \
      | sed -n '1,30p'
    if printf '%s\n' "$out" | grep -qiE 'AMD|RADV|Radeon'; then
      ok "AMD Vulkan device detected"
    else
      warn "No AMD device in vulkaninfo output"
      mark_warn
    fi
  else
    record_fail "No Vulkan physical devices reported by vulkaninfo" "Check the amdgpu driver (/dev/dri) and reinstall mesa-vulkan-drivers"
  fi
}

check_capabilities() {
  log "Hardware capabilities"

  # Compute units: Vulkan does not expose them; ROCm/OpenCL do.
  local cus=""
  if have_cmd rocminfo; then
    cus="$(rocminfo 2>/dev/null | awk '/Device Type:/{isgpu=($NF=="GPU")} isgpu && /Compute Unit:/{print $NF; exit}')"
  fi
  if [[ -z "$cus" ]] && have_cmd clinfo; then
    cus="$(clinfo 2>/dev/null | awk '/Max compute units:/{print $NF; exit}')"
  fi
  if [[ -n "$cus" ]]; then
    ok "Compute units (GPU): ${cus}"
  else
    info "Compute units: not exposed by Vulkan (install rocminfo or clinfo to read it)"
  fi

  # Memory clock from amdgpu sysfs - a bandwidth hint.
  local f cur
  for f in /sys/class/drm/card*/device/pp_dpm_mclk; do
    [[ -r "$f" ]] || continue
    cur="$(awk '/\*/{print $2; exit}' "$f")"
    if [[ -n "$cur" ]]; then
      ok "Memory clock: ${cur} (measure real bandwidth with rocBandwidthTest or BabelStream)"
    fi
    break
  done

  if ! have_cmd vulkaninfo; then
    info "Memory/datatype capabilities need vulkaninfo (sudo apt install vulkan-tools)"
    return 0
  fi

  local tmp rc=0
  tmp="$(mktemp "${TMPDIR:-/tmp}/vkcap.XXXXXX")"
  vulkaninfo >"$tmp" 2>&1 || rc=$?
  if [[ "$rc" -ne 0 || ! -s "$tmp" ]]; then
    warn "Could not collect full vulkaninfo output (rc=$rc)"
    mark_warn
    rm -f "$tmp"
    return 0
  fi

  # Largest single memory allocation the driver accepts (GPU0).
  local max_alloc="" max_alloc_bytes=0
  max_alloc="$(awk '/maxMemoryAllocationSize/{print $3; exit}' "$tmp")"
  if [[ -n "$max_alloc" ]]; then
    max_alloc_bytes=$(( max_alloc ))
    ok "Max single Vulkan allocation: $(human_size "$max_alloc_bytes")"
  fi

  # Memory heaps: dedicated (device-local) vs shared with the host.
  local heap_lines idx sz budget used kind eff
  heap_lines="$(awk '
    /^GPU0:/ {gpu=1}
    gpu && /^GPU[1-9][0-9]*:/ {exit}
    gpu && /memoryHeaps: count =/ {h=1; next}
    h && /^memoryTypes: count =/ {exit}
    h && /memoryHeaps\[[0-9]+\]:/ {
      match($0, /\[[0-9]+\]/)
      cur=substr($0, RSTART+1, RLENGTH-2)
      size[cur]="?"; budget[cur]="?"; usage[cur]="?"; dev[cur]="shared with host"
      order[++n]=cur; next
    }
    h && cur != "" && /size   =/ {size[cur]=$3}
    h && cur != "" && /budget =/ {budget[cur]=$3}
    h && cur != "" && /usage  =/ {usage[cur]=$3}
    h && cur != "" && /MEMORY_HEAP_DEVICE_LOCAL_BIT/ {dev[cur]="dedicated VRAM"}
    END {
      for (i=1; i<=n; i++) {
        c=order[i]
        printf "%s %s %s %s %s\n", c, size[c], budget[c], usage[c], dev[c]
      }
    }
  ' "$tmp")"

  if [[ -n "$heap_lines" ]]; then
    while read -r idx sz budget used kind; do
      [[ -n "$idx" ]] || continue
      ok "Heap ${idx} (${kind}): $(human_size "$budget") budget, $(human_size "$used") used, $(human_size "$sz") total"
      if [[ "$budget" =~ ^[0-9]+$ && "$max_alloc_bytes" -gt 0 ]]; then
        eff=$(( budget < max_alloc_bytes ? budget : max_alloc_bytes ))
        info "  largest single allocation: ~$(human_size "$eff") (min of heap budget and max allocation)"
      fi
    done <<< "$heap_lines"
  fi

  # Datatype-related features and extensions.
  info "Datatype-related device features:"
  local feat val
  for feat in shaderFloat64 shaderInt64 shaderInt16 shaderInt8 shaderFloat16 \
              storageBuffer16BitAccess uniformAndStorageBuffer16BitAccess \
              storagePushConstant16 storageInputOutput16 shaderBufferInt64Atomics; do
    val="$(awk -v k="$feat" '$1==k {print $3; exit}' "$tmp")"
    if [[ -n "$val" ]]; then
      printf '        %-36s = %s\n' "$feat" "$val"
    fi
  done
  local ext
  for ext in VK_KHR_cooperative_matrix VK_KHR_shader_float8 VK_KHR_shader_bfloat16 VK_EXT_shader_float8; do
    if grep -q "$ext" "$tmp"; then
      ok "Vulkan extension supported: ${ext}"
    fi
  done

  rm -f "$tmp"
}

# Basic memory tests: delegate to memory_test_vulkan.sh in quick mode so this
# check stays fast. The advanced size sweep lives in memory_test_vulkan.sh.
check_memory_tests() {
  log "Vulkan memory tests (basic)"
  local helper="${SCRIPT_DIR}/memory_test_vulkan.sh"
  if [[ ! -f "$helper" ]]; then
    info "memory_test_vulkan.sh not found next to this script; skipping allocation/bandwidth tests"
    return 0
  fi

  local out rc=0
  out="$(bash "$helper" --quick 2>&1)" || rc=$?
  printf '%s\n' "$out" | sed 's/^/    /'
  if [[ "$rc" -ne 0 ]]; then
    warn "memory_test_vulkan.sh --quick exited with rc=$rc"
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
  echo "Result: OK (Vulkan capability checks passed)"
  return 0
}

main() {
  echo 'WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.' >&2
  print_header
  check_gpu
  check_kernel_driver
  check_loader
  check_driver_packages
  check_icd
  check_env
  check_vulkaninfo
  check_capabilities
  check_memory_tests
  summary
}

main "$@"
