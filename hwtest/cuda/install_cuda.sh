#!/usr/bin/env bash
set -euo pipefail

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running with elevated privileges.

# Install the NVIDIA CUDA toolkit (and optionally the driver) on Ubuntu, the
# CUDA counterpart of ../rocm/install_rocm.sh.
# - Adds NVIDIA's CUDA apt repository (cuda-keyring)
# - Installs cuda-toolkit (or cuda-toolkit-<ver> with CUDA_VERSION)
# - Optionally installs the NVIDIA driver (cuda-drivers) when none is present
# - Adds the user to the 'video' group, writes a log, and verifies the install
#
# Run as root: sudo bash ./install_cuda.sh
# Env:
#   CUDA_PACKAGE        package to install (default: cuda-toolkit)
#   CUDA_VERSION        toolkit version suffix, e.g. 12-6 -> cuda-toolkit-12-6
#   INSTALL_DRIVER      yes|no - install cuda-drivers if nvidia-smi is missing
#   PURGE_EXISTING_CUDA yes|no - purge detected cuda-* packages first
#   CUDA_INSTALL_LOG    log path (default ./install_cuda.log, 'none' disables)

log() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n[WARN] %s\n' "$*" >&2; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

LOG_FILE=""
setup_logging() {
  case "${CUDA_INSTALL_LOG:-}" in
    none|off)
      LOG_FILE=""
      return 0
      ;;
  esac

  LOG_FILE="${CUDA_INSTALL_LOG:-${PWD}/install_cuda.log}"
  if ! mkdir -p "$(dirname "${LOG_FILE}")" 2>/dev/null || ! touch "${LOG_FILE}" 2>/dev/null; then
    printf '\n[WARN] Cannot write install log at %s; continuing without logging.\n' "${LOG_FILE}" >&2
    LOG_FILE=""
    return 0
  fi

  chmod 0644 "${LOG_FILE}" 2>/dev/null || true
  if [[ -n "${SUDO_UID:-}" && -n "${SUDO_GID:-}" ]]; then
    chown "${SUDO_UID}:${SUDO_GID}" "${LOG_FILE}" 2>/dev/null || true
  fi

  exec > >(tee -a "${LOG_FILE}") 2>&1

  # Keep child tools line-buffered instead of silent block-buffered chunks.
  if command -v stdbuf >/dev/null 2>&1; then
    local stdbuf_preload
    stdbuf_preload="$(stdbuf -oL -eL printenv LD_PRELOAD 2>/dev/null || true)"
    if [[ -n "${stdbuf_preload}" ]]; then
      export _STDBUF_O=L _STDBUF_E=L
      export LD_PRELOAD="${stdbuf_preload}${LD_PRELOAD:+:${LD_PRELOAD}}"
    fi
  fi

  printf '\n============================================================\n'
  printf ' install_cuda.sh started: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')"
  printf ' command: %s\n' "$*"
  printf ' user: %s (EUID=%s)\n' "$(id -un 2>/dev/null || echo unknown)" "${EUID}"
  printf ' log: %s (appending)\n' "${LOG_FILE}"
  printf '============================================================\n'
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Please run as root (e.g. sudo bash ./install_cuda.sh)"
  fi
}

have_cmd() { command -v "$1" >/dev/null 2>&1; }

check_os() {
  if [[ ! -f /etc/os-release ]]; then
    die "Cannot detect OS: /etc/os-release not found."
  fi
  # shellcheck disable=SC1091
  . /etc/os-release
  if [[ "${ID:-}" != "ubuntu" ]]; then
    warn "This script is written for Ubuntu. Detected ID=${ID:-unknown}."
  fi
  case "${VERSION_ID:-}" in
    24.04|22.04) ;;
    *) warn "Tested on Ubuntu 22.04/24.04; detected VERSION_ID=${VERSION_ID:-unknown}. Continuing anyway." ;;
  esac
  log "Detected OS: ${PRETTY_NAME:-unknown}"
}

show_system_info() {
  log "System / GPU:"
  if [[ -r /proc/cpuinfo ]]; then
    echo "  CPU: $(grep -m1 '^model name' /proc/cpuinfo | sed 's/^[^:]*:[[:space:]]*//')"
  fi
  if [[ -r /proc/meminfo ]]; then
    echo "  Memory: $(awk '/^MemTotal:/{printf "%.1f GiB", $2/1024/1024}' /proc/meminfo)"
  fi
  echo "  Kernel: $(uname -srm)"
  if have_cmd lspci; then
    lspci -nn | grep -Ei 'vga|3d|display' | sed 's/^/  /' || true
  fi
}

list_installed_cuda_packages() {
  if ! have_cmd dpkg-query; then
    return 0
  fi
  dpkg-query -W -f='${Package} ${Status}\n' 2>/dev/null \
    | awk '$4=="installed" {print $1}' \
    | grep -E '^cuda' || true
}

check_existing_cuda() {
  local has=0
  local reasons=()
  if [[ -d /usr/local/cuda ]]; then
    has=1
    reasons+=("/usr/local/cuda exists")
  fi
  local pkgs
  pkgs="$(list_installed_cuda_packages)"
  if [[ -n "${pkgs}" ]]; then
    has=1
    reasons+=("$(printf '%s\n' "${pkgs}" | wc -l | tr -d ' ') cuda package(s) installed")
  fi

  if [[ "$has" -eq 0 ]]; then
    log "No existing CUDA toolkit detected."
    return 0
  fi

  warn "Existing CUDA installation detected:"
  local r
  for r in "${reasons[@]}"; do
    echo "  - ${r}" >&2
  done

  local purge="${PURGE_EXISTING_CUDA:-}"
  if [[ -z "$purge" ]]; then
    if [[ -t 0 ]]; then
      read -r -p "Purge detected cuda-* packages before installing? [y/N] " ans
      case "${ans,,}" in
        y|yes) purge=yes ;;
        *) purge=no ;;
      esac
    else
      warn "No TTY to prompt; keeping the existing CUDA install (set PURGE_EXISTING_CUDA=yes|no)."
      purge=no
    fi
  fi

  case "${purge,,}" in
    y|yes|1|true)
      log "Purging cuda-* packages (the NVIDIA driver is kept)..."
      if [[ -n "${pkgs}" ]]; then
        # shellcheck disable=SC2086
        apt-get remove --purge -y ${pkgs} 2>&1 || warn "Some CUDA packages could not be purged."
        apt-get autoremove -y 2>&1 || true
      fi
      rm -rf /usr/local/cuda /usr/local/cuda-* 2>/dev/null || true
      ;;
    *)
      log "Keeping the existing CUDA install; continuing may cause package conflicts."
      ;;
  esac
}

add_cuda_repo() {
  local keyring_url repo_id
  repo_id="${ID:-ubuntu}${VERSION_ID//./}"
  keyring_url="https://developer.download.nvidia.com/compute/cuda/repos/${repo_id}/x86_64/cuda-keyring_1.1-1_all.deb"
  log "Adding NVIDIA CUDA repository (${repo_id}) ..."
  local tmp_deb="/tmp/cuda-keyring.deb"
  curl -fsSL -o "${tmp_deb}" "${keyring_url}" \
    || die "Could not download ${keyring_url}"
  apt-get install -y "${tmp_deb}"
  rm -f "${tmp_deb}"
  apt-get update
}

install_driver() {
  log "NVIDIA driver"
  if have_cmd nvidia-smi; then
    ok_msg="$(nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null | head -n1 || true)"
    [[ -n "$ok_msg" ]] && log "Driver already present: ${ok_msg}"
    return 0
  fi

  warn "No NVIDIA driver detected (nvidia-smi missing)."
  local do_driver="${INSTALL_DRIVER:-}"
  if [[ -z "$do_driver" ]]; then
    if [[ -t 0 ]]; then
      read -r -p "Install the NVIDIA driver (cuda-drivers) now? [y/N] " ans
      case "${ans,,}" in
        y|yes) do_driver=yes ;;
        *) do_driver=no ;;
      esac
    else
      do_driver=no
    fi
  fi

  case "${do_driver,,}" in
    y|yes|1|true)
      log "Installing cuda-drivers ..."
      apt-get install -y cuda-drivers || warn "cuda-drivers installation failed; install a driver manually (e.g. ubuntu-drivers autoinstall)."
      ;;
    *)
      warn "Skipping driver install. CUDA will not work until an NVIDIA driver is installed:"
      warn "  sudo apt install cuda-drivers   (or: sudo ubuntu-drivers autoinstall)"
      ;;
  esac
}

install_cuda_toolkit() {
  log "Installing CUDA toolkit..."
  local pkg="${CUDA_PACKAGE:-cuda-toolkit}"
  if [[ -n "${CUDA_VERSION:-}" ]]; then
    pkg="cuda-toolkit-${CUDA_VERSION//./-}"
  fi
  apt-get install -y "${pkg}" || die "Failed to install ${pkg}"
}

configure_user_groups() {
  local target_user="${SUDO_USER:-${USER:-}}"
  if [[ -z "${target_user}" || "${target_user}" == "root" ]]; then
    warn "Could not determine a non-root target user (SUDO_USER/USER). Skipping group add."
    return 0
  fi
  log "Adding user '${target_user}' to group: video ..."
  usermod -aG video "${target_user}" || warn "Failed to add group (maybe already set)."
}

print_post_steps() {
  log "Post-install steps"
  cat <<'MSG'

1) Re-login (or reboot) so group changes and the driver take effect.

2) Verify the install:
   bash ./check_cuda_install.sh
   nvidia-smi
   nvcc --version

3) If nvcc is not in PATH:
   export PATH=/usr/local/cuda/bin:$PATH
   export LD_LIBRARY_PATH=/usr/local/cuda/lib64:$LD_LIBRARY_PATH

4) Run the memory tests:
   bash ./memory_test_cuda.sh
   bash ./memory_test_cuda.sh --quick
MSG
}

main() {
  echo "WARNING: This script is AI-generated and provided \"as is\". Use at your own risk. Review before running." >&2
  require_root
  check_os
  show_system_info
  check_existing_cuda
  add_cuda_repo
  install_driver
  install_cuda_toolkit
  configure_user_groups
  print_post_steps
}

# ----------------------------
# Entry point: report the result and verify the install
# ----------------------------

report_on_exit() {
  local rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    printf '\n[ERROR] install_cuda.sh exited with code %d (see messages above).\n' "${rc}" >&2
  fi
}

setup_logging "$@"
trap report_on_exit EXIT

main_rc=0
main "$@" || main_rc=$?

if [[ "${main_rc}" -ne 0 ]]; then
  warn "CUDA install FAILED (exit code ${main_rc}). See the errors above."
  exit "${main_rc}"
fi

log "CUDA install completed successfully."

check_script="${SCRIPT_DIR}/check_cuda_install.sh"
if [[ ! -f "${check_script}" ]]; then
  warn "check_cuda_install.sh not found next to this script (${check_script}); skipping verification."
  exit 0
fi

log "Running post-install verification: ${check_script}"
check_rc=0
PATH="/usr/local/cuda/bin:${PATH}" CUDA_CHECK_SKIP_KERNEL=1 bash "${check_script}" || check_rc=$?
case "${check_rc}" in
  0)
    log "Post-install verification PASSED."
    exit 0
    ;;
  1)
    warn "Post-install verification passed with warnings (review them above)."
    exit 0
    ;;
  *)
    warn "Post-install verification FAILED (exit code ${check_rc}). The install may be incomplete."
    exit "${check_rc}"
    ;;
esac
