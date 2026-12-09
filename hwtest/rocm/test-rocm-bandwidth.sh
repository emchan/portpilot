#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.
# Note: we do not use set -e so the script can continue reporting even if a sub-test fails.

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '\n[WARN] %s\n' "$*" >&2; }
info() { printf '    %s\n' "$*"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Result capture (for summary table)
RES_CPUCPU="NOT RUN"
RES_CPUGPU="NOT RUN / N/A"
RES_GPUGPU="NOT RUN / N/A"
RES_ROCM_TOOLS="missing"
RES_GPU_COUNT="unknown"
RES_HW_TYPE="unknown"
RES_VRAM_DEDICATED="unknown"
RES_TOTAL_MEM="unknown"

print_header() {
  echo "============================================================"
  echo " ROCm bandwidth test helper (CPU-CPU, CPU-GPU, GPU-GPU)"
  echo "============================================================"
}

detect_system() {
  log "System info"
  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    info "OS: ${PRETTY_NAME:-unknown}"
  fi
  info "Kernel: $(uname -r 2>&1 || true)"
  info "Host: $(hostname 2>&1 || true)"
  # Total system memory (from /proc/meminfo)
  if [[ -f /proc/meminfo ]]; then
    local mem_kb
    mem_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo 2>&1 || true)"
    if [[ -n "${mem_kb}" ]]; then
      local mem_gib
      mem_gib="$(awk -v kb="${mem_kb}" 'BEGIN{printf "%.1f GiB", kb/1024/1024}')"
      RES_TOTAL_MEM="${mem_gib} (${mem_kb} kB)"
      info "Total system memory: ${RES_TOTAL_MEM}"
    fi
  fi
}

detect_rocm() {
  log "ROCm detection"
  if [[ -d /opt/rocm ]]; then
    info "/opt/rocm exists"
  else
    warn "/opt/rocm not found (ROCm may not be installed)"
  fi

  if have_cmd rocminfo; then
    info "rocminfo: found ($(command -v rocminfo))"
  else
    warn "rocminfo not found in PATH"
  fi

  if have_cmd rocm-smi; then
    info "rocm-smi: found ($(command -v rocm-smi))"
  else
    warn "rocm-smi not found in PATH"
  fi

  if have_cmd rocBandwidthTest; then
    info "rocBandwidthTest: found ($(command -v rocBandwidthTest))"
    RES_ROCM_TOOLS="rocBandwidthTest found"
  elif have_cmd rocbandwidthtest; then
    info "rocbandwidthtest: found ($(command -v rocbandwidthtest))"
    RES_ROCM_TOOLS="rocbandwidthtest found"
  else
    warn "rocBandwidthTest/rocbandwidthtest not found in PATH"
    RES_ROCM_TOOLS="rocBandwidthTest not installed"
  fi
}

list_gpus() {
  log "GPU/device enumeration"
  if have_cmd rocminfo; then
    echo "--- rocminfo (Agents summary) ---"
    local roc_out
    roc_out="$(rocminfo 2>&1 || true)"
    echo "$roc_out" | sed -n '1,120p'
    echo "..."
    echo "(Tip: run 'rocminfo | less' for full output)"
    # Count GPU compute agents (Device Type: GPU). More accurate than counting 'gfx' name lines.
    local agent_gpus
    agent_gpus="$(echo "$roc_out" | awk '/^[[:space:]]*Device Type:[[:space:]]*/{print $NF}' | grep -c '^GPU$' || true)"
    if [[ -z "${agent_gpus}" ]]; then
      agent_gpus="0"
    fi
    RES_GPU_COUNT="${agent_gpus}"
    # Try to get marketing/name for HW type
    local gpu_name
    gpu_name="$(echo "$roc_out" | grep -m1 'Marketing Name:' | sed 's/.*Marketing Name:[[:space:]]*//' || true)"
    if [[ -z "${gpu_name}" ]]; then
      gpu_name="$(echo "$roc_out" | grep -m1 'Name:' | sed 's/.*Name:[[:space:]]*//' || true)"
    fi
    if [[ -n "${gpu_name}" ]]; then
      RES_HW_TYPE="${gpu_name}"
    fi
  elif have_cmd lspci; then
    echo "--- lspci (AMD/Display) ---"
    local lsp
    lsp="$(lspci -nn 2>&1 | grep -Ei 'vga|3d|display' || true)"
    echo "$lsp"
    RES_GPU_COUNT="see lspci (no rocminfo)"
    RES_HW_TYPE="$(echo "$lsp" | head -n1 | sed 's/^[^:]*: //')"
    [[ -n "${RES_HW_TYPE}" ]] || RES_HW_TYPE="unknown (from lspci)"
  else
    warn "No rocminfo/lspci available to list GPUs."
    RES_GPU_COUNT="unknown"
    RES_HW_TYPE="unknown"
  fi

  # VRAM/dedicated memory best effort from rocm-smi
  if have_cmd rocm-smi; then
    echo
    echo "--- rocm-smi ---"
    local smi_out
    smi_out="$(rocm-smi 2>&1 || true)"
    echo "$smi_out" | sed -n '1,80p'
    local vram_line vram_bytes
    vram_line="$(rocm-smi --showmeminfo vram 2>&1 || true)"
    vram_bytes="$(echo "$vram_line" | grep -Eo 'Total[[:space:]]*Memory[[:space:]]*\(B\)[[:space:]]*:[[:space:]]*[0-9]+' | grep -Eo '[0-9]+$' | head -n1 || true)"
    if [[ -n "${vram_bytes}" && "${vram_bytes}" -gt 0 ]]; then
      local vram_mib vram_gib
      vram_mib="$(( vram_bytes / 1024 / 1024 ))"
      vram_gib="$(awk -v b="${vram_bytes}" 'BEGIN{printf "%.2f GiB", b/1024/1024/1024}')"
      RES_VRAM_DEDICATED="${vram_gib} (${vram_mib} MiB, from rocm-smi)"
    else
      RES_VRAM_DEDICATED="unknown/not reported (APU/shared memory possible)"
    fi
  else
    if [[ "${RES_VRAM_DEDICATED}" == "unknown" ]]; then
      RES_VRAM_DEDICATED="unknown (no rocm-smi)"
    fi
  fi
}

test_cpu_cpu() {
  log "CPU-CPU memory bandwidth (host RAM)"
  echo "This measures system memory copy bandwidth (CPU side). Results vary by tool."

  if have_cmd mbw; then
    info "Using mbw (array size 512 MiB, 3 runs)..."
    local out
    out="$(mbw -n 3 512 2>&1 || true)"
    echo "$out" | sed -n '1,60p'
    # Try to extract a reasonable number (best effort)
    local best
    best="$(echo "$out" | grep -Eo 'AVG[[:space:]]*:[[:space:]]*[0-9.]+' | tail -n1 | grep -Eo '[0-9.]+' || true)"
    if [[ -n "${best}" ]]; then
      RES_CPUCPU="~${best} MiB/s (mbw AVG, see details above)"
    else
      RES_CPUCPU="ran (mbw); see details above"
    fi
    return 0
  fi

  if have_cmd sysbench; then
    info "Using sysbench memory test (1G, sequential)..."
    local outw outr
    outw="$(sysbench memory --memory-block-size=1M --memory-total-size=1G --memory-oper=write run 2>&1 || true)"
    outr="$(sysbench memory --memory-block-size=1M --memory-total-size=1G --memory-oper=read run 2>&1 || true)"
    echo "$outw" | sed -n '1,40p'
    echo "$outr" | sed -n '1,40p'
    local bw
    bw="$(echo "$outr" | grep -Eo '[0-9.]+[[:space:]]*(MiB|GiB)/sec' | tail -n1 || true)"
    if [[ -n "${bw}" ]]; then
      RES_CPUCPU="see details; last read ~${bw} (sysbench)"
    else
      RES_CPUCPU="ran (sysbench); see details above"
    fi
    return 0
  fi

  if have_cmd python3; then
    info "Using a quick Python3 memcpy benchmark (rough estimate)..."
    local out
    out="$(python3 - <<'PY'
import time
nbytes = 512 * 1024 * 1024
src = bytearray(nbytes)
dst = bytearray(nbytes)
dst[:] = src
best = 0.0
for i in range(3):
    t0 = time.perf_counter()
    dst[:] = src
    t1 = time.perf_counter()
    sec = t1 - t0
    if sec <= 0:
        continue
    bw = (nbytes / sec) / (1024**3)
    print(f"run {i+1}: {sec:.4f}s, ~{bw:.2f} GiB/s (copy)")
    best = max(best, bw)
print(f"BEST={best:.2f}")
PY
2>&1 || true)"
    echo "$out" | sed -n '1,30p'
    local best
    best="$(echo "$out" | grep -Eo 'BEST=[0-9.]+' | cut -d= -f2 || true)"
    if [[ -n "${best}" ]]; then
      RES_CPUCPU="~${best} GiB/s (python memcpy, rough)"
    else
      RES_CPUCPU="ran (python); see details above"
    fi
    return 0
  fi

  warn "No mbw/sysbench/python3 available for a CPU memory bandwidth test."
  info "Install one of: mbw, sysbench, or ensure python3 is present."
  RES_CPUCPU="not tested (no tool)"
}

test_cpu_gpu() {
  log "CPU <-> GPU bandwidth (host-device transfers)"
  echo "This is typically measured by rocBandwidthTest (if installed)."
  echo "We test around GPU dedicated (VRAM) size: at dedicated size and above it (larger allocations; may exercise host/borrowed-memory paths depending on tool)."

  local rbt=""
  if have_cmd rocBandwidthTest; then
    rbt="rocBandwidthTest"
  elif have_cmd rocbandwidthtest; then
    rbt="rocbandwidthtest"
  fi

  # Estimate VRAM (dedicated) in MiB from rocm-smi if possible
  local vram_mib="unknown"
  if have_cmd rocm-smi; then
    # Try to parse VRAM total from rocm-smi output (common formats vary); best effort
    local vram_line
    vram_line="$(rocm-smi --showmeminfo vram 2>&1 || true)"
    # Look for something like "VRAM Total Memory (B): 123456789" or in MiB/GiB lines
    local vram_bytes
    vram_bytes="$(echo "$vram_line" | grep -Eo 'Total[[:space:]]*Memory[[:space:]]*\(B\)[[:space:]]*:[[:space:]]*[0-9]+' | grep -Eo '[0-9]+$' | head -n1 || true)"
    if [[ -n "${vram_bytes}" && "${vram_bytes}" -gt 0 ]]; then
      vram_mib="$(( vram_bytes / 1024 / 1024 ))"
    else
      # fallback: try to parse "VRAM Total ... MiB"
      local vram_mib_str
      vram_mib_str="$(echo "$vram_line" | grep -Eo 'Total.*[0-9]+[[:space:]]*MiB' | grep -Eo '[0-9]+' | head -n1 || true)"
      if [[ -n "${vram_mib_str}" ]]; then
        vram_mib="${vram_mib_str}"
      fi
    fi
  fi
  info "Estimated GPU dedicated memory (VRAM): ${vram_mib} MiB (best effort)"

  if [[ -n "${rbt}" ]]; then
    info "Running: ${rbt} (default modes) first..."
    echo "----- ${rbt} default output (truncated to ~80 lines) -----"
    local out_default
    out_default="$("${rbt}" 2>&1 || true)"
    echo "$out_default" | sed -n '1,80p'
    echo "----- end default (truncated) -----"

    # Try size-focused runs if rocBandwidthTest supports common flags; otherwise note it.
    local size_notes=""
    if [[ "${vram_mib}" != "unknown" && "${vram_mib}" -gt 0 ]]; then
      # Choose sizes: ~dedicated (use 90% to be safe), and above dedicated (1.5x, capped reasonably)
      local size_at=$(( vram_mib * 90 / 100 ))
      local size_above=$(( vram_mib * 150 / 100 ))
      # Keep sizes reasonable (MiB). rocBandwidthTest often takes bytes or has specific flags; try common forms.
      info "Attempting size-focused tests (best effort): at ~${size_at} MiB and above ~${size_above} MiB"
      echo "  (If ${rbt} doesn't accept these flags, it will error and we continue.)"

      # Try a few common flag patterns (non-fatal)
      echo "----- ${rbt} attempt: size ~${size_at} MiB -----"
      "${rbt}" --help 2>&1 | sed -n '1,60p' >/tmp/.rbt_help.txt || true
      # Try: --bufferSize or -s in MiB/bytes? We'll try common variants.
      if "${rbt}" -s "${size_at}M" 2>&1 | sed -n '1,60p'; then
        size_notes+="ran -s ${size_at}M; "
      elif "${rbt}" --size "${size_at}M" 2>&1 | sed -n '1,60p'; then
        size_notes+="ran --size ${size_at}M; "
      else
        warn "Size flag not supported or failed for ~${size_at} MiB (skipping)."
      fi

      echo "----- ${rbt} attempt: size ~${size_above} MiB (above dedicated) -----"
      if "${rbt}" -s "${size_above}M" 2>&1 | sed -n '1,60p'; then
        size_notes+="ran -s ${size_above}M (above dedicated); "
      elif "${rbt}" --size "${size_above}M" 2>&1 | sed -n '1,60p'; then
        size_notes+="ran --size ${size_above}M (above dedicated); "
      else
        warn "Size flag not supported or failed for ~${size_above} MiB (skipping)."
      fi
    else
      info "VRAM size unknown; skipping explicit size-focused runs."
    fi

    if echo "$out_default" | grep -qiE 'bandwidth|GiB/s|GB/s|MB/s|h2d|d2h|host to device|device to host'; then
      RES_CPUGPU="ran (${rbt}) default; VRAM~${vram_mib}MiB. ${size_notes:-no size-flag runs.} See output above."
    else
      RES_CPUGPU="ran (${rbt}); VRAM~${vram_mib}MiB. ${size_notes:-}parsed little bandwidth text (see output)."
    fi
    info "For full/custom runs, see: ${rbt} --help"
  else
    warn "rocBandwidthTest not installed."
    info "Install it via your package manager if available (e.g. run ./install_bandwidth_package.sh)."
    RES_CPUGPU="not tested (rocBandwidthTest missing; VRAM~${vram_mib}MiB)"
  fi
}

test_gpu_gpu() {
  log "GPU <-> GPU bandwidth (peer/device-to-device)"
  echo "Notes:"
  echo "  - On systems with a single GPU/iGPU, there is no second GPU for true peer GPU-GPU tests."
  echo "  - rocBandwidthTest may include device-to-device tests if multiple devices are detected."
  echo "  - Dedicated VRAM (reported): ${RES_VRAM_DEDICATED}; Total system RAM: ${RES_TOTAL_MEM}"

  local rbt=""
  if have_cmd rocBandwidthTest; then
    rbt="rocBandwidthTest"
  elif have_cmd rocbandwidthtest; then
    rbt="rocbandwidthtest"
  fi

  local agent_gpus="${RES_GPU_COUNT}"
  if [[ "${agent_gpus}" =~ ^[0-9]+$ ]]; then
    info "Detected GPU agents (Device Type GPU): ${agent_gpus}"
    if [[ "${agent_gpus}" -le 1 ]]; then
      warn "Only ~1 GPU agent detected. True GPU-GPU peer bandwidth test is not applicable."
      RES_GPUGPU="N/A (single GPU agent; dedicated VRAM ${RES_VRAM_DEDICATED})"
    else
      RES_GPUGPU="multiple agents detected; run rocBandwidthTest and check D2D. Dedicated VRAM ${RES_VRAM_DEDICATED}"
    fi
  else
    info "GPU agent count unknown (${agent_gpus})."
    RES_GPUGPU="unknown (could not count GPUs). Dedicated VRAM ${RES_VRAM_DEDICATED}"
  fi

  if [[ -n "${rbt}" ]]; then
    info "If ${rbt} ran above, look for 'Device to Device' / 'D2D' sections in its output."
  else
    if [[ "${RES_GPUGPU}" != N/A* && "${RES_GPUGPU}" != "unknown"* ]]; then
      RES_GPUGPU="not tested (rocBandwidthTest missing). Dedicated VRAM ${RES_VRAM_DEDICATED}"
    fi
  fi
}

print_summary_table() {
  log "Summary (table)"
  echo ""
  printf "%-22s | %s\n" "Field" "Value"
  printf "%-22s-+-%s\n" "----------------------" "------------------------------------------------------------------"
  printf "%-22s | %s\n" "HW type (GPU)" "${RES_HW_TYPE}"
  printf "%-22s | %s\n" "GPU agents (ROCm)" "${RES_GPU_COUNT}"
  printf "%-22s | %s\n" "Dedicated VRAM (GPU)" "${RES_VRAM_DEDICATED}"
  printf "%-22s | %s\n" "Total system memory" "${RES_TOTAL_MEM}"
  printf "%-22s | %s\n" "ROCm bw tools" "${RES_ROCM_TOOLS}"
  echo ""
  printf "%-22s | %s\n" "Test" "Result"
  printf "%-22s-+-%s\n" "----------------------" "------------------------------------------------------------------"
  printf "%-22s | %s\n" "CPU-CPU (host RAM)" "${RES_CPUCPU}"
  printf "%-22s | %s\n" "CPU-GPU (H2D/D2H)" "${RES_CPUGPU}"
  printf "%-22s | %s\n" "GPU-GPU (D2D/P2P)" "${RES_GPUGPU}"
  echo ""
}

print_footer() {
  log "Notes"
  cat <<'MSG'
- CPU-CPU is a host memory copy/read benchmark (tool-dependent).
- CPU-GPU tests in this script attempt rocBandwidthTest around GPU dedicated VRAM size (at ~90% of reported VRAM) and above it (~1.5x) when the tool supports size flags; otherwise only default run is done.
- GPU-GPU (D2D/P2P) is not meaningful on a single GPU/agent; rocBandwidthTest is required for accurate numbers.
- Install rocBandwidthTest via ./install_bandwidth_package.sh if packages exist in your ROCm repos.
- Reboot after ROCm install; ensure user is in video/render groups; verify with rocm-smi/rocminfo.
MSG
}

main() {
  echo "WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running." >&2
  print_header
  detect_system
  detect_rocm
  list_gpus
  test_cpu_cpu
  test_cpu_gpu
  test_gpu_gpu
  print_summary_table
  print_footer
}

main "$@"
