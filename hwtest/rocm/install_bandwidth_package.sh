#!/usr/bin/env bash
set -euo pipefail

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running with elevated privileges.

# Install ROCm bandwidth / validation tools (best effort) on Ubuntu.
# Common tools:
# - rocBandwidthTest (bandwidth test utility)
# - ROCm Validation Suite (rvs) / rocm-validation-suite packages (varies by release)
#
# Notes:
# - Package names vary by ROCm release and distro. This script tries common names.
# - Requires ROCm repositories to be configured (e.g. via amdgpu-install).
# - Run as root: sudo bash ./install_bandwidth_package.sh

log() { printf '\n==> %s\n' "$*"; }
warn() { printf '\n[WARN] %s\n' "$*" >&2; }
die() { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Please run as root (e.g. sudo bash ./install_bandwidth_package.sh)"
  fi
}

check_os() {
  if [[ -f /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    log "Detected OS: ${PRETTY_NAME:-unknown}"
  else
    warn "Cannot read /etc/os-release"
  fi
}

check_rocm() {
  if [[ -d /opt/rocm ]]; then
    log "Found /opt/rocm"
    if [[ -x /opt/rocm/bin/rocminfo ]]; then
      log "rocminfo available: /opt/rocm/bin/rocminfo"
    fi
  else
    warn "/opt/rocm not found. ROCm may not be installed."
  fi

  # Show ROCm package policy (helpful for choosing build source/version)
  log "APT policy/info for ROCm core packages (if installed/configured):"
  if command -v apt >/dev/null 2>&1; then
    apt policy rocm-core 2>&1 | sed -n '1,20p' || true
    echo ""
    apt policy rocm 2>&1 | sed -n '1,20p' || true
    echo ""
    log "Installed amdrocm core packages (sample):"
    dpkg -l 2>&1 | grep -E '^ii[[:space:]]+amdrocm-core' | sed -n '1,10p' || true
  else
    warn "apt not found; cannot show package policy."
  fi
}

apt_update_safe() {
  log "Running apt-get update..."
  apt-get update
}

install_if_available() {
  local pkg="$1"
  if apt-cache show "${pkg}" >/dev/null 2>&1; then
    log "Installing package: ${pkg}"
    apt-get install -y "${pkg}"
    return 0
  else
    warn "Package not found in APT repos: ${pkg}"
    return 1
  fi
}

try_install_bandwidth_tools() {
  log "Attempting to install ROCm bandwidth/validation tools..."

  local installed_any=0

  # Common package names (vary across ROCm versions)
  # rocBandwidthTest is sometimes packaged as rocbandwidthtest or rocm-bandwidth-test
  if install_if_available "rocbandwidthtest"; then
    installed_any=1
  fi
  if install_if_available "rocm-bandwidth-test"; then
    installed_any=1
  fi

  # ROCm Validation Suite (RVS)
  if install_if_available "rocm-validation-suite"; then
    installed_any=1
  fi
  if install_if_available "rvs"; then
    installed_any=1
  fi

  # Some distros/package sets may include these meta/dev helpers
  install_if_available "rocm-dev" >/dev/null 2>&1 || true

  if [[ "${installed_any}" -eq 0 ]]; then
    warn "No known bandwidth/validation packages were installed from APT."
    warn "Try searching manually, e.g.: apt search rocbandwidth | cat; apt search rvs | cat"
  fi
}

ask_build_from_source() {
  # Allow non-interactive override: BUILD_FROM_SOURCE=yes|no
  if [[ -n "${BUILD_FROM_SOURCE:-}" ]]; then
    case "${BUILD_FROM_SOURCE,,}" in
      y|yes|1|true) return 0 ;;
      n|no|0|false) return 1 ;;
      *) warn "Unknown BUILD_FROM_SOURCE='${BUILD_FROM_SOURCE}', ignoring." ;;
    esac
  fi

  # If not a TTY (piped), do not prompt
  if [[ ! -t 0 ]]; then
    warn "No TTY available to prompt; skipping build-from-source. Set BUILD_FROM_SOURCE=yes to force."
    return 1
  fi

  echo ""
  read -r -p "No ROCm bandwidth packages found via APT. Build rocBandwidthTest from source now? [y/N] " ans
  case "${ans,,}" in
    y|yes) return 0 ;;
    *) return 1 ;;
  esac
}

build_rocbandwidthtest_from_source() {
  log "Attempting to build rocBandwidthTest from source (best effort)..."

  if [[ ! -d /opt/rocm ]]; then
    warn "/opt/rocm not found. ROCm is likely required; build may fail."
  fi

  local build_deps=(git cmake build-essential)
  log "Installing build dependencies (git, cmake, build-essential) if needed..."
  apt-get update
  apt-get install -y --no-install-recommends "${build_deps[@]}" pkg-config || {
    warn "Failed to install some build dependencies. Continuing anyway..."
  }

  local src_dir="${ROCBWTEST_SRC_DIR:-/tmp/rocBandwidthTest}"
  # Note: repo name varies by ROCm generation; override with ROCBWTEST_REPO if needed.
  local repo_url="${ROCBWTEST_REPO:-https://github.com/ROCm/rocBandwidthTest.git}"
  local branch="${ROCBWTEST_BRANCH:-}"

  if [[ -d "${src_dir}/.git" ]]; then
    log "Using existing source dir: ${src_dir}"
    # If dir not writable or git operations may fail due to perms, offer cleanup
    if [[ ! -w "${src_dir}" || ! -w "${src_dir}/.git" ]]; then
      warn "Source dir ${src_dir} is not writable (possible root-owned files)."
      if [[ -n "${CLEAN_SRC_DIR:-}" ]]; then
        case "${CLEAN_SRC_DIR,,}" in
          y|yes|1|true) sudo rm -rf "${src_dir}" 2>&1 || rm -rf "${src_dir}" 2>&1 || die "Failed to remove ${src_dir}." ;;
          *) die "Cannot proceed with non-writable ${src_dir}. Set CLEAN_SRC_DIR=yes to auto-remove or remove it manually (sudo rm -rf ${src_dir})." ;;
        esac
      elif [[ -t 0 ]]; then
        read -r -p "Remove and re-clone ${src_dir}? [y/N] " ans
        case "${ans,,}" in
          y|yes) sudo rm -rf "${src_dir}" 2>&1 || rm -rf "${src_dir}" 2>&1 || die "Failed to remove ${src_dir}." ;;
          *) die "Aborted. Remove ${src_dir} manually (e.g. sudo rm -rf ${src_dir}) then re-run." ;;
        esac
      else
        die "Source dir ${src_dir} not writable and no TTY to prompt. Run: sudo rm -rf ${src_dir} (or set CLEAN_SRC_DIR=yes)."
      fi
    else
      GIT_TERMINAL_PROMPT=0 git -C "${src_dir}" pull --ff-only || warn "git pull failed; continuing with existing tree."
    fi
  fi

  if [[ ! -d "${src_dir}/.git" ]]; then
    log "Cloning ${repo_url} into ${src_dir} ..."
    if [[ -e "${src_dir}" ]]; then
      warn "Existing path ${src_dir} found."
      if [[ -n "${CLEAN_SRC_DIR:-}" ]]; then
        case "${CLEAN_SRC_DIR,,}" in
          y|yes|1|true) sudo rm -rf "${src_dir}" 2>&1 || rm -rf "${src_dir}" 2>&1 || die "Failed to remove ${src_dir}." ;;
          *) die "Refusing to overwrite ${src_dir}. Set CLEAN_SRC_DIR=yes or remove it manually (sudo rm -rf ${src_dir})." ;;
        esac
      elif [[ -t 0 ]]; then
        read -r -p "Remove existing ${src_dir} and clone fresh? [y/N] " ans
        case "${ans,,}" in
          y|yes) sudo rm -rf "${src_dir}" 2>&1 || rm -rf "${src_dir}" 2>&1 || die "Failed to remove ${src_dir}." ;;
          *) die "Aborted. Remove ${src_dir} manually (e.g. sudo rm -rf ${src_dir}) then re-run." ;;
        esac
      else
        die "Existing ${src_dir} present and no TTY. Run: sudo rm -rf ${src_dir} (or set CLEAN_SRC_DIR=yes)."
      fi
    fi
    if [[ -n "${branch}" ]]; then
      GIT_TERMINAL_PROMPT=0 git clone --depth 1 --branch "${branch}" "${repo_url}" "${src_dir}" || die "git clone failed. Tried: ${repo_url} (branch ${branch}). Fix: set ROCBWTEST_REPO to a valid repo URL, or place source at ${src_dir} with a .git or CMakeLists.txt and re-run. Example: ROCBWTEST_REPO=https://github.com/ROCm/rocm_bandwidth_test.git sudo -E bash ./install_bandwidth_package.sh"
    else
      GIT_TERMINAL_PROMPT=0 git clone --depth 1 "${repo_url}" "${src_dir}" || die "git clone failed. Tried: ${repo_url}. Fix: set ROCBWTEST_REPO to a valid repo URL (some ROCm versions use different repos), or clone manually into ${src_dir} and re-run. Example: ROCBWTEST_REPO=https://github.com/ROCm/rocm_bandwidth_test.git sudo -E bash ./install_bandwidth_package.sh"
    fi
  fi

  local build_dir="${src_dir}/build"
  mkdir -p "${build_dir}"
  log "Configuring with CMake (ROCM_PATH=/opt/rocm if present)..."
  local rocm_path="/opt/rocm"
  if [[ ! -d "${rocm_path}" ]]; then
    rocm_path="${ROCM_PATH:-}"
  fi

  pushd "${build_dir}" >/dev/null
  if [[ -n "${rocm_path}" && -d "${rocm_path}" ]]; then
    cmake .. -DCMAKE_BUILD_TYPE=Release -DROCM_PATH="${rocm_path}" -DCMAKE_PREFIX_PATH="${rocm_path}"
  else
    cmake .. -DCMAKE_BUILD_TYPE=Release
  fi

  log "Building..."
  cmake --build . --parallel "$(nproc || echo 2)"

  log "Build finished. Looking for rocBandwidthTest binary..."
  local found_bin
  found_bin="$(find "${build_dir}" -maxdepth 3 -type f -name 'rocBandwidthTest*' -perm -111 2>&1 | head -n1 || true)"
  if [[ -z "${found_bin}" ]]; then
    found_bin="$(find "${build_dir}" -maxdepth 3 -type f -name 'rocbandwidthtest*' 2>&1 | head -n1 || true)"
  fi
  if [[ -n "${found_bin}" ]]; then
    log "Built binary: ${found_bin}"
    echo "You can run it directly, e.g.: ${found_bin}"
    # Try to install to /usr/local/bin if writable
    if [[ -w /usr/local/bin ]]; then
      cp -f "${found_bin}" /usr/local/bin/rocBandwidthTest 2>&1 || true
      log "Copied to /usr/local/bin/rocBandwidthTest (if copy succeeded)."
    else
      warn "Cannot write to /usr/local/bin. Copy manually if desired."
    fi
  else
    warn "Could not locate built rocBandwidthTest binary under ${build_dir}. Check build output above."
  fi
  popd >/dev/null
}

print_hints() {
  log "Done. Quick checks / next steps:"
  cat <<'MSG'

Try to locate installed binaries:
  find /opt/rocm -name 'rocbandwidthtest*' -not -path '*/proc/*' 2>&1 | sed -n '1,80p'
  find /opt/rocm -name 'rvs*' -not -path '*/proc/*' 2>&1 | sed -n '1,80p'
  command -v rocBandwidthTest 2>&1 || true
  command -v rvs 2>&1 || true

If packages were not found (common on some ROCm repo setups):
- Ensure ROCm repos are configured (run ./install_rocm.sh / amdgpu-install again).
- You can also build rocBandwidthTest from source (this script can prompt to do that).
- Check AMD docs for your ROCm version/Ubuntu release for correct package names:
  https://rocm.docs.amd.com/projects/install-on-linux/en/latest/

Examples (after install/build, names may vary):
  rocBandwidthTest
  /opt/rocm/bin/rocBandwidthTest

MSG
}

check_existing_bandwidth_install() {
  local found_any=0
  local found_items=()

  if command -v rocBandwidthTest >/dev/null 2>&1; then
    found_items+=("rocBandwidthTest ($(command -v rocBandwidthTest))")
    found_any=1
  fi
  if command -v rocbandwidthtest >/dev/null 2>&1; then
    found_items+=("rocbandwidthtest ($(command -v rocbandwidthtest))")
    found_any=1
  fi
  # Check common install locations
  if [[ -x /usr/local/bin/rocBandwidthTest ]]; then
    found_items+=("/usr/local/bin/rocBandwidthTest")
    found_any=1
  fi
  if compgen -G "/opt/rocm*/bin/*bandwidth*" >/dev/null 2>&1; then
    while IFS= read -r f; do
      found_items+=("$f")
    done < <(ls -1 /opt/rocm*/bin/*bandwidth* 2>&1 | sed -n '1,10p')
    found_any=1
  fi

  if [[ "${found_any}" -eq 0 ]]; then
    return 0
  fi

  warn "Existing ROCm bandwidth/validation tools appear to be installed:"
  for it in "${found_items[@]}"; do
    echo "  - ${it}"
  done

  local purge="${PURGE_EXISTING_BW:-}"
  if [[ -n "${purge}" ]]; then
    case "${purge,,}" in
      y|yes|1|true)
        log "PURGE_EXISTING_BW=${purge} set; removing detected files/binaries where safe..."
        # Try to remove common locations (best effort)
        sudo rm -f /usr/local/bin/rocBandwidthTest 2>&1 || rm -f /usr/local/bin/rocBandwidthTest 2>&1 || true
        warn "Package-based installs (apt/dpkg) not auto-purged here; remove manually if needed (e.g. apt remove/purge related packages)."
        return 0
        ;;
      n|no|0|false)
        log "PURGE_EXISTING_BW=${purge} set; keeping existing install."
        return 0
        ;;
      *) warn "Unknown PURGE_EXISTING_BW='${purge}', ignoring." ;;
    esac
  fi

  if [[ -t 0 ]]; then
    echo ""
    read -r -p "Purge/remove existing ROCm bandwidth tool installation(s) before continuing? [y/N] " ans
    case "${ans,,}" in
      y|yes)
        log "Removing detected files/binaries where safe..."
        sudo rm -f /usr/local/bin/rocBandwidthTest 2>&1 || rm -f /usr/local/bin/rocBandwidthTest 2>&1 || true
        warn "If installed via APT/dpkg, you may also want to run: sudo apt purge <package> (check with dpkg -l | grep -i bandwidth)."
        ;;
      *)
        log "Keeping existing install."
        ;;
    esac
  else
    warn "No TTY to prompt about purging existing install. Set PURGE_EXISTING_BW=yes/no to control non-interactively."
  fi
}

main() {
  echo "WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running." >&2
  require_root
  check_os
  check_rocm
  check_existing_bandwidth_install
  apt_update_safe
  try_install_bandwidth_tools

  # Offer build-from-source if nothing obvious installed by packages in this run
  if ! command -v rocBandwidthTest >/dev/null 2>&1 && ! command -v rocbandwidthtest >/dev/null 2>&1; then
    if ask_build_from_source; then
      build_rocbandwidthtest_from_source
    else
      log "Skipping build-from-source."
    fi
  else
    log "rocBandwidthTest already found in PATH; skipping build-from-source prompt."
  fi

  print_hints
}

main "$@"
