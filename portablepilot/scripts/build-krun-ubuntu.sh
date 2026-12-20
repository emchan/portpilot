#!/usr/bin/env bash
set -euo pipefail

# Build a "krun" stack on Ubuntu (24.04+) from source:
#   1) libkrunfw  - guest kernel/firmware bundle used by libkrun
#   2) libkrun    - VMM library (KVM on Linux)
#   3) crun       - OCI runtime built with libkrun support (provides "krun")
#
# This gives Podman a krun runtime: podman --runtime krun run ...
#
# Usage:
#   ./scripts/build-krun-ubuntu.sh            # build+install to /usr/local (uses sudo for install)
#   PREFIX=$HOME/.local ./scripts/build-krun-ubuntu.sh   # install to user prefix (no sudo needed for install)
#
# Notes:
# - Requires network access to fetch sources (git) and Rust toolchain (rustup).
# - libkrun main branch is 2.0-dev; for production pin a stable-* branch/tag.
# - Tested target: Ubuntu 24.04 (noble) x86_64/aarch64 with KVM (/dev/kvm).

PREFIX="${PREFIX:-/usr/local}"
WORKDIR="${WORKDIR:-$HOME/src/krun-build}"
JOBS="${JOBS:-$(nproc)}"

# Optional pins (set to a tag/branch/commit for reproducibility)
LIBKRUNFW_REF="${LIBKRUNFW_REF:-main}"
LIBKRUN_REF="${LIBKRUN_REF:-main}"
CRUN_REF="${CRUN_REF:-main}"

log() { echo "[build-krun] $*"; }
die() { echo "[build-krun] ERROR: $*" >&2; exit 1; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "missing command: $1"; }

install_deps() {
  log "installing build dependencies (sudo apt)..."
  sudo apt-get update
  # libkrunfw (builds a Linux kernel)
  sudo apt-get install -y \
    git build-essential flex bison bc libelf-dev python3 python3-pyelftools \
    pkg-config libssl-dev xz-utils

  # libkrun
  sudo apt-get install -y \
    make gcc clang libclang-dev patchelf curl ca-certificates

  # crun
  sudo apt-get install -y \
    make git gcc build-essential pkgconf libtool \
    libsystemd-dev libprotobuf-c-dev libcap-dev libseccomp-dev libjson-c-dev \
    autoconf python3 automake
}

ensure_rust() {
  if ! command -v cargo >/dev/null 2>&1; then
    log "installing Rust toolchain (rustup, user-local)..."
    curl https://sh.rustup.rs -sSf | sh -s -- -y
  fi
  # shellcheck disable=SC1090
  source "$HOME/.cargo/env"
  need_cmd cargo
  need_cmd rustc
  local arch target
  arch="$(uname -m)"
  case "$arch" in
    x86_64)  target="x86_64-unknown-linux-musl" ;;
    aarch64) target="aarch64-unknown-linux-musl" ;;
    *) die "unsupported arch for musl target: $arch" ;;
  esac
  log "ensuring rust target $target"
  rustup target add "$target"
}

clone_or_update() {
  local url="$1" dir="$2" ref="$3"
  if [ -d "$dir/.git" ]; then
    log "updating $dir"
    git -C "$dir" fetch --depth 1 origin "$ref" || true
    git -C "$dir" checkout "$ref" || true
    git -C "$dir" pull --ff-only || true
  else
    log "cloning $url ($ref)"
    git clone --depth 1 --branch "$ref" "$url" "$dir" 2>/dev/null || {
      git clone "$url" "$dir"
      git -C "$dir" checkout "$ref"
    }
  fi
}

build_libkrunfw() {
  local src="$WORKDIR/libkrunfw"
  clone_or_update "https://github.com/containers/libkrunfw.git" "$src" "$LIBKRUNFW_REF"
  # Workaround: upstream Makefile passes $(MAKEFLAGS) on the command line,
  # which can turn GNU make's 'w' (print-directory) flag into a bogus target.
  if grep -q '$(MAKE) $(MAKEFLAGS) $(KERNEL_FLAGS)' "$src/Makefile"; then
    log "patching libkrunfw Makefile (MAKEFLAGS -> no-op on cmdline)"
    sed -i 's/$(MAKE) $(MAKEFLAGS) $(KERNEL_FLAGS)/$(MAKE) $(KERNEL_FLAGS)/g' "$src/Makefile"
  fi
  log "building libkrunfw"
  make -C "$src" -j"$JOBS"
  log "installing libkrunfw to $PREFIX"
  if [ -w "$PREFIX" ] || [ -w "$(dirname "$PREFIX")" ]; then
    make -C "$src" PREFIX="$PREFIX" install
  else
    sudo make -C "$src" PREFIX="$PREFIX" install
  fi
}

build_libkrun() {
  local src="$WORKDIR/libkrun"
  clone_or_update "https://github.com/containers/libkrun.git" "$src" "$LIBKRUN_REF"
  # make sure pkg-config can find libkrunfw.pc if installed under non-standard prefix
  export PKG_CONFIG_PATH="$PREFIX/lib64/pkgconfig:$PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
  export LD_LIBRARY_PATH="$PREFIX/lib64:$PREFIX/lib:${LD_LIBRARY_PATH:-}"
  log "building libkrun (BLK=1 NET=1 GPU=1)"
  make -C "$src" -j"$JOBS" BLK=1 NET=1 GPU=1
  log "installing libkrun to $PREFIX"
  if [ -w "$PREFIX" ] || [ -w "$(dirname "$PREFIX")" ]; then
    make -C "$src" PREFIX="$PREFIX" BLK=1 NET=1 GPU=1 install
  else
    sudo make -C "$src" PREFIX="$PREFIX" BLK=1 NET=1 GPU=1 install
  fi
}

build_crun() {
  local src="$WORKDIR/crun"
  clone_or_update "https://github.com/containers/crun.git" "$src" "$CRUN_REF"
  export PKG_CONFIG_PATH="$PREFIX/lib64/pkgconfig:$PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
  export LD_LIBRARY_PATH="$PREFIX/lib64:$PREFIX/lib:${LD_LIBRARY_PATH:-}"
  log "building crun with libkrun support"
  pushd "$src" >/dev/null
  ./autogen.sh
  ./configure --with-libkrun --prefix="$PREFIX"
  make -j"$JOBS"
  log "installing crun to $PREFIX"
  if [ -w "$PREFIX" ] || [ -w "$(dirname "$PREFIX")" ]; then
    make install
  else
    sudo make install
  fi
  popd >/dev/null

  # Provide a 'krun' command (Podman uses --runtime krun which resolves to 'krun' in PATH)
  local bindir="$PREFIX/bin"
  if [ -x "$bindir/crun" ] && [ ! -e "$bindir/krun" ]; then
    log "linking $bindir/krun -> crun"
    if [ -w "$bindir" ]; then ln -sf crun "$bindir/krun"; else sudo ln -sf crun "$bindir/krun"; fi
  fi
}

post_install_notes() {
  cat <<EOF

[build-krun] done.
Installed under: $PREFIX

Make sure the runtime is discoverable:
  export PATH="$PREFIX/bin:\$PATH"
  export LD_LIBRARY_PATH="$PREFIX/lib64:$PREFIX/lib:\${LD_LIBRARY_PATH:-}"
  krun --version
  podman --runtime krun run --rm alpine echo hello

If podman can't find libkrun/libkrunfw at runtime, add library paths to ldconfig (system install) e.g.:
  echo "$PREFIX/lib64" | sudo tee /etc/ld.so.conf.d/krun.conf
  echo "$PREFIX/lib"    | sudo tee -a /etc/ld.so.conf.d/krun.conf
  sudo ldconfig

KVM is required on Linux: ensure /dev/kvm exists and your user has access (kvm group).
EOF
}

main() {
  mkdir -p "$WORKDIR"
  install_deps
  ensure_rust
  build_libkrunfw
  build_libkrun
  build_crun
  post_install_notes
}

main "$@"
