#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.
#
# Enable Vulkan on WSL2 (NVIDIA/AMD) by installing Mesa's Dozen (dzn) driver,
# which translates Vulkan calls to Direct3D 12 and reaches the GPU through
# /dev/dxg. Ubuntu's mesa-vulkan-drivers package does not build dzn, so this
# script fetches a build from the kisak-mesa PPA and either:
#   * extracts it under ~/.local/share/mesa-dzn and writes an ICD manifest
#     there (default: no root, no system-wide change), or
#   * installs it system-wide via the PPA (--system, needs sudo).
#
# Dozen is explicitly non-conformant ("testing use only"); treat the numbers
# it produces as indicative, not as a driver quality reference.
#
# Usage: bash ./setup_dozen.sh [options]
#   --prefix DIR    user-local install dir (default: ~/.local/share/mesa-dzn)
#   --system        install/upgrade Mesa via ppa:kisak/turtle (sudo)
#   --adapter NAME  D3D12 adapter name substring (default: auto -> NVIDIA/AMD)
#   --check         report whether Dozen is available; change nothing
#   --print-env     print shell exports for the available Dozen ICD
#   --run           run memory_test_vulkan.sh with Dozen (full sweep)
#   --quick         like --run, but with the fast --quick sweep
#   --remove        remove the user-local install
#   --force         re-download/re-extract even if already present
#   -h, --help
#
# Exit codes: 0 = OK, 1 = warnings/unavailable, 2 = failure.

log()  { printf '\n==> %s\n' "$*" >&2; }
info() { printf '    %s\n' "$*" >&2; }
ok()   { printf '    [OK] %s\n' "$*" >&2; }
warn() { printf '    [WARN] %s\n' "$*" >&2; }
fail() { printf '    [FAIL] %s\n' "$*" >&2; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

is_wsl() {
  [[ -n "${WSL_DISTRO_NAME:-}" ]] && return 0
  grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

PPA="ppa:kisak/turtle"
PPA_POOL="https://ppa.launchpadcontent.net/kisak/turtle/ubuntu/pool/main/m/mesa"
WSL_LIB_DIR="/usr/lib/wsl/lib"

usage() {
  sed -n '/^# Usage:/,/^# Exit codes:/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------

mode="setup"          # setup | check | remove
prefix="${HOME}/.local/share/mesa-dzn"
use_system=0
force=0
print_env=0
run=0
adapter="${MESA_D3D12_DEFAULT_ADAPTER_NAME:-}"
tester_args=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix)
      [[ $# -ge 2 ]] || { fail "--prefix needs a directory"; exit 2; }
      prefix="$2"; shift 2
      ;;
    --system) use_system=1; shift ;;
    --adapter)
      [[ $# -ge 2 ]] || { fail "--adapter needs a name"; exit 2; }
      adapter="$2"; shift 2
      ;;
    --check) mode="check"; shift ;;
    --print-env) print_env=1; shift ;;
    --run) run=1; shift ;;
    --quick) run=1; tester_args+=(--quick); shift ;;
    --remove) mode="remove"; shift ;;
    --force) force=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *)
      fail "unknown option '$1'"
      usage >&2
      exit 2
      ;;
  esac
done

prefix="${prefix/#\~/$HOME}"
prefix="$(realpath -m "$prefix")"

case "$prefix" in
  ""|"/"|"$HOME")
    fail "refusing to use '$prefix' as the install prefix"
    exit 2
    ;;
esac

# ---------------------------------------------------------------------------
# Host / vendor detection
# ---------------------------------------------------------------------------

detect_adapter() {
  [[ -n "$adapter" ]] && return 0
  if have_cmd nvidia-smi && nvidia-smi -L 2>/dev/null | grep -q '^GPU '; then
    adapter="NVIDIA"; return 0
  fi
  if [[ -e /dev/kfd ]] || [[ -d /sys/module/amdgpu ]]; then
    adapter="AMD"; return 0
  fi
  if have_cmd lspci; then
    if lspci 2>/dev/null | grep -Ei '(vga|3d|display)[^:]*:.*nvidia' >/dev/null; then
      adapter="NVIDIA"; return 0
    fi
    if lspci 2>/dev/null | grep -Ei '(vga|3d|display)[^:]*:.*(amd|ati)' >/dev/null; then
      adapter="AMD"; return 0
    fi
  fi
  return 1
}

# ---------------------------------------------------------------------------
# Network helpers
# ---------------------------------------------------------------------------

fetch_stdout() {
  if have_cmd curl; then
    curl -fsSL --retry 2 --max-time 60 "$1"
  elif have_cmd wget; then
    wget -qO- --timeout=60 "$1"
  else
    fail "need curl or wget to download the Dozen package"
    return 127
  fi
}

fetch_file() {
  if have_cmd curl; then
    curl -fsSL --retry 2 --max-time 300 -o "$2" "$1"
  elif have_cmd wget; then
    wget -q --timeout=300 -O "$2" "$1"
  else
    fail "need curl or wget to download the Dozen package"
    return 127
  fi
}

# ---------------------------------------------------------------------------
# ICD discovery / environment
# ---------------------------------------------------------------------------

find_local_manifest() {
  local m="$prefix/dzn_icd.json" lib
  [[ -s "$m" ]] || return 1
  lib="$(sed -n 's/.*"library_path"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$m" | head -n1)"
  [[ -n "$lib" && -e "$lib" ]] || return 1
  printf '%s\n' "$m"
}

find_system_manifest() {
  local f
  for f in /usr/share/vulkan/icd.d/dzn_icd*.json \
           /usr/local/share/vulkan/icd.d/dzn_icd*.json \
           "${HOME}/.local/share/vulkan/icd.d/dzn_icd*.json"; do
    [[ -e "$f" ]] && { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

print_env_exports() {
  local manifest="$1"
  printf 'export VK_DRIVER_FILES=%q\n' "$manifest"
  printf 'export VK_ICD_FILENAMES=%q\n' "$manifest"
  [[ -n "$adapter" ]] && printf 'export MESA_D3D12_DEFAULT_ADAPTER_NAME=%q\n' "$adapter"
  if [[ -d "$WSL_LIB_DIR" ]]; then
    printf 'export LD_LIBRARY_PATH="%s${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"\n' "$WSL_LIB_DIR"
  fi
  return 0
}

# Run a command with the Dozen ICD and the WSL D3D12 libraries visible.
run_with_icd() {
  local manifest="$1"; shift
  local -a envs=(VK_DRIVER_FILES="$manifest" VK_ICD_FILENAMES="$manifest")
  [[ -n "$adapter" ]] && envs+=(MESA_D3D12_DEFAULT_ADAPTER_NAME="$adapter")
  if [[ -d "$WSL_LIB_DIR" ]]; then
    envs+=(LD_LIBRARY_PATH="$WSL_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}")
  fi
  env "${envs[@]}" "$@"
}

write_env_file() {
  local manifest="$1" envfile="$2"
  {
    printf '# Generated by %s on %s\n' "$(basename "$0")" "$(date -Iseconds)"
    printf '# source this file to use the user-local Dozen ICD.\n'
    print_env_exports "$manifest"
  } >"$envfile"
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

check_prereqs() {
  local rc=0
  if ! have_cmd dpkg-deb; then
    fail "dpkg-deb not found (install dpkg)"
    rc=1
  fi
  if ! ldconfig -p 2>/dev/null | grep -q 'libvulkan\.so\.1'; then
    warn "Vulkan loader (libvulkan.so.1) not found; sudo apt install libvulkan1 vulkan-tools"
    rc=1
  fi
  if [[ ! -e /usr/include/vulkan/vulkan.h ]]; then
    warn "Vulkan headers not found; the memory test needs sudo apt install libvulkan-dev"
    rc=1
  fi
  if is_wsl && [[ ! -e "$WSL_LIB_DIR/libd3d12.so" ]]; then
    warn "WSL D3D12 libraries missing ($WSL_LIB_DIR/libd3d12.so); Dozen cannot reach the GPU"
    rc=1
  fi
  if ! is_wsl; then
    warn "Dozen needs WSL2 (/dev/dxg + D3D12); this host does not look like WSL"
    rc=1
  fi
  return "$rc"
}

verify_dozen() {
  local manifest="$1" out dev
  if ! have_cmd vulkaninfo; then
    warn "vulkaninfo not found; cannot verify the device (sudo apt install vulkan-tools)"
    return 1
  fi
  out="$(run_with_icd "$manifest" vulkaninfo --summary 2>&1)" || true
  dev="$(printf '%s\n' "$out" | sed -n 's/.*deviceName[[:space:]]*=[[:space:]]*//p' | head -n1)"
  if [[ -z "$dev" ]]; then
    fail "Dozen ICD is installed but Vulkan reported no device"
    printf '%s\n' "$out" | tail -n 15 | sed 's/^/    /' >&2
    return 1
  fi
  if [[ "$dev" != *Direct3D12* && "$dev" != *Dozen* ]]; then
    warn "Vulkan device is '$dev', not the Dozen/Direct3D12 device"
    return 1
  fi
  ok "Dozen device: $dev"
  return 0
}

# ---------------------------------------------------------------------------
# Install paths
# ---------------------------------------------------------------------------

require_release() {
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
  fi
  codename="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
  if [[ -z "$codename" ]]; then
    fail "cannot determine the distribution codename from /etc/os-release"
    return 1
  fi
  case "${ID:-}" in
    ubuntu|linuxmint|pop) ;;
    *)
      warn "unknown distribution '${ID:-?}'; the PPA only publishes Ubuntu builds"
      ;;
  esac
  return 0
}

install_local() {
  require_release || return 2
  check_prereqs || true

  if [[ "$force" -eq 0 ]] && find_local_manifest >/dev/null; then
    info "Dozen already installed under $prefix (use --force to refresh)"
    local manifest
    manifest="$(find_local_manifest)"
    verify_dozen "$manifest" || true
    return 0
  fi

  local letter listing deb tmpdir debpath lib src_manifest manifest
  letter="${codename:0:1}"

  log "Looking up mesa-vulkan-drivers for $codename (suffix ~$letter) in $PPA"
  listing="$(fetch_stdout "$PPA_POOL/")" || {
    fail "could not fetch the PPA package index"
    return 2
  }
  deb="$(printf '%s\n' "$listing" \
    | grep -oE 'mesa-vulkan-drivers_[0-9][^"<> ]*_amd64\.deb' \
    | grep -E "~${letter}_amd64\.deb$" \
    | sort -uV | tail -n1)"
  if [[ -z "$deb" ]]; then
    local avail
    avail="$(printf '%s\n' "$listing" \
      | grep -oE 'mesa-vulkan-drivers_[^"<> ]*_[a-z]_amd64\.deb' \
      | sed 's/.*~\([a-z]\)_amd64\.deb/\1/' | sort -u | tr '\n' ' ')"
    fail "no mesa-vulkan-drivers build for '$codename' in $PPA"
    [[ -n "$avail" ]] && info "published release suffixes: $avail"
    return 2
  fi

  tmpdir="$(mktemp -d "${TMPDIR:-/tmp}/dozen.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmpdir'" EXIT
  debpath="$tmpdir/$deb"

  log "Downloading $deb"
  fetch_file "$PPA_POOL/$deb" "$debpath" || {
    fail "download failed: $PPA_POOL/$deb"
    return 2
  }

  log "Extracting into $prefix"
  [[ "$force" -eq 1 ]] && rm -rf "$prefix"
  mkdir -p "$prefix"
  dpkg-deb -x "$debpath" "$prefix" || {
    fail "dpkg-deb -x failed on $debpath"
    return 2
  }

  lib="$(find "$prefix" -type f -name 'libvulkan_dzn.so' -print -quit 2>/dev/null)"
  if [[ -z "$lib" ]]; then
    fail "package $deb does not contain libvulkan_dzn.so"
    return 2
  fi

  src_manifest="$(find "$prefix" -type f -path '*/vulkan/icd.d/dzn_icd*.json' -print -quit 2>/dev/null)"
  manifest="$prefix/dzn_icd.json"
  if [[ -n "$src_manifest" ]]; then
    sed -E 's|("library_path"[[:space:]]*:[[:space:]]*")[^"]*(")|\1'"$lib"'\2|' \
      "$src_manifest" >"$manifest"
  else
    cat >"$manifest" <<EOF
{
    "ICD": {
        "api_version": "1.1.305",
        "library_path": "$lib"
    },
    "file_format_version": "1.0.0"
}
EOF
  fi

  write_env_file "$manifest" "$prefix/env.sh"
  ok "installed Dozen into $prefix"
  info "ICD manifest: $manifest"
  info "env file:     $prefix/env.sh"

  verify_dozen "$manifest" || true
  return 0
}

install_system() {
  require_release || return 2
  check_prereqs || true
  if ! have_cmd add-apt-repository; then
    fail "add-apt-repository not found (sudo apt install software-properties-common)"
    return 2
  fi

  local -a sudo_cmd=()
  if [[ "$(id -u)" -ne 0 ]]; then
    if ! have_cmd sudo; then
      fail "--system needs root or sudo"
      return 2
    fi
    sudo_cmd=(sudo)
  fi

  log "Installing Mesa + Vulkan tools from $PPA (this upgrades system Mesa)"
  "${sudo_cmd[@]}" add-apt-repository -y "$PPA" || return 2
  "${sudo_cmd[@]}" apt-get update || return 2
  "${sudo_cmd[@]}" apt-get install -y mesa-vulkan-drivers vulkan-tools || return 2

  local manifest
  if manifest="$(find_system_manifest)"; then
    ok "system Dozen ICD: $manifest"
    verify_dozen "$manifest" || true
    return 0
  fi
  fail "installation finished but no dzn ICD manifest was found"
  return 2
}

remove_local() {
  if [[ ! -e "$prefix" ]]; then
    info "nothing to remove at $prefix"
    return 0
  fi
  rm -rf "$prefix" || { fail "could not remove $prefix"; return 2; }
  ok "removed $prefix"
  info "system-wide Dozen (if installed) was left untouched"
  return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

detect_adapter || true

case "$mode" in
  remove)
    remove_local
    exit $?
    ;;
  check)
    manifest=""
    if manifest="$(find_local_manifest)"; then
      ok "user-local Dozen ICD: $manifest"
    elif manifest="$(find_system_manifest)"; then
      ok "system Dozen ICD: $manifest"
    else
      warn "Dozen is not installed"
      info "run: bash $0            (user-local, no sudo)"
      info "or:  bash $0 --system   (system-wide, sudo)"
      exit 1
    fi
    verify_dozen "$manifest" || exit 1
    exit 0
    ;;
esac

if [[ "$use_system" -eq 1 ]]; then
  install_system
  rc=$?
  if [[ "$rc" -ne 0 ]]; then
    exit "$rc"
  fi
  manifest="$(find_system_manifest)"
else
  install_local
  rc=$?
  if [[ "$rc" -ne 0 ]]; then
    exit "$rc"
  fi
  manifest="$(find_local_manifest)"
fi

[[ -n "${manifest:-}" ]] || { fail "no Dozen ICD manifest available"; exit 2; }

if [[ "$print_env" -eq 1 ]]; then
  print_env_exports "$manifest"
  exit 0
fi

if [[ "$run" -eq 1 ]]; then
  if [[ ! -f "$SCRIPT_DIR/memory_test_vulkan.sh" ]]; then
    fail "memory_test_vulkan.sh not found next to this script"
    exit 2
  fi
  if [[ ! -e /usr/include/vulkan/vulkan.h ]]; then
    fail "Vulkan headers missing (sudo apt install libvulkan-dev); cannot build the tester"
    exit 2
  fi
  log "Running memory_test_vulkan.sh through Dozen${adapter:+ ($adapter)}"
  run_with_icd "$manifest" bash "$SCRIPT_DIR/memory_test_vulkan.sh" "${tester_args[@]}"
  exit $?
fi

cat >&2 <<EOF

Dozen is ready. Use it in one of these ways:

  source ${prefix}/env.sh
  python3 ${SCRIPT_DIR}/../test_compare.py --mode bandwidth --quick --label wsl-dzn

  bash $0 --run --quick          # memory_test_vulkan.sh, fast sweep
  bash $0 --run                  # memory_test_vulkan.sh, full sweep
  bash $0 --print-env            # exports only, for eval "\$(bash $0 --print-env)"

Dozen is non-conformant ("testing use only"); treat the numbers as indicative.
EOF
