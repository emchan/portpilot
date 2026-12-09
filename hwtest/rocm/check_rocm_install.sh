#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.
# Check for a "proper" ROCm install (best-effort sanity checks)

log()  { printf '\n==> %s\n' "$*"; }
ok()   { printf '    [OK] %s\n' "$*"; }
warn() { printf '    [WARN] %s\n' "$*" >&2; }
fail() { printf '    [FAIL] %s\n' "$*" >&2; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

FAILS=0
WARNS=0

mark_fail() { FAILS=$((FAILS + 1)); }
mark_warn() { WARNS=$((WARNS + 1)); }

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
  ok "Kernel: $(uname -r 2>&1 || true)"
}

check_paths() {
  log "ROCm paths"
  if [[ -d /opt/rocm ]]; then
    ok "/opt/rocm exists"
  else
    fail "/opt/rocm not found"
    mark_fail
  fi

  if [[ -L /opt/rocm/bin || -d /opt/rocm/bin ]]; then
    ok "/opt/rocm/bin present"
  else
    warn "/opt/rocm/bin missing"
    mark_warn
  fi

  if [[ -n "${ROCM_PATH:-}" ]]; then
    ok "ROCM_PATH=${ROCM_PATH}"
  else
    warn "ROCM_PATH not set (often not required if defaults used)"
    mark_warn
  fi

  if [[ -n "${PATH:-}" ]] && echo ":${PATH}:" | grep -q ':/opt/rocm/bin:'; then
    ok "/opt/rocm/bin is in PATH"
  else
    warn "/opt/rocm/bin not found in PATH"
    mark_warn
  fi
}

check_binaries() {
  log "Key binaries"
  local bins=(rocminfo rocm-smi)
  for b in "${bins[@]}"; do
    if have_cmd "$b"; then
      ok "$b: $(command -v "$b")"
    else
      fail "$b not found in PATH"
      mark_fail
    fi
  done

  # Optional newer tools
  if have_cmd amd-smi; then
    ok "amd-smi: $(command -v amd-smi) (optional/modern)"
  else
    warn "amd-smi not found (optional on some installs)"
    mark_warn
  fi

  if have_cmd hipconfig; then
    ok "hipconfig: $(command -v hipconfig)"
  else
    warn "hipconfig not found (optional depending on install)"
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
    fail "rocminfo missing; cannot run sanity check"
    mark_fail
    return 0
  fi

  local out rc
  out="$(rocminfo 2>&1)"; rc=$?
  if [[ $rc -ne 0 ]]; then
    fail "rocminfo exited non-zero (rc=$rc)"
    mark_fail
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

summary() {
  log "Summary"
  echo "  Failures: ${FAILS}"
  echo "  Warnings: ${WARNS}"
  if [[ "${FAILS}" -gt 0 ]]; then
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
  echo "WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running." >&2
  print_header
  check_os
  check_paths
  check_binaries
  check_groups
  run_rocminfo
  run_rocm_smi
  summary
}

main "$@"
