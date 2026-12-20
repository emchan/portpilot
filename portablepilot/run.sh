#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ISO="${ISO:-$ROOT_DIR/out/portablepilot.iso}"

# Flags: --rebuild (force build), --no-build (boot only), --no-boot (build only,
# do not auto-start QEMU afterwards; used by scripts/build-iso-qemu-cloud.sh).
BUILD=auto
NO_BOOT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --rebuild)  BUILD=yes; shift ;;
    --no-build) BUILD=no;  shift ;;
    --no-boot)  NO_BOOT=1; shift ;;
    *) break ;;
  esac
done

# Remaining args: pass through to run-qemu.sh (e.g. explicit ISO path)
if [ $# -gt 0 ]; then
  exec "$ROOT_DIR/scripts/run-qemu.sh" "$@"
fi

# Determine whether we're in the builder container or on the host.
# A .dockerenv file is present in most containers; the builder image also
# bakes the auto/config at /live-build-auto-config/auto/config.
IN_CONTAINER=0
if [ -f /.dockerenv ] || [ -f /run/.containerenv ] || [ -f /live-build-auto-config/auto/config ]; then
  IN_CONTAINER=1
fi
# Also treat the live-build builder environment as "container" when the
# auto config is present at the expected location.
if [ -f /live-build-auto-config/auto/config ] && [ -d /project ]; then
  IN_CONTAINER=1
fi

# Default behaviour: build only when the ISO is missing; --rebuild forces it.
if [ "$BUILD" = auto ]; then
  if [ -f "$ISO" ]; then BUILD=no; else BUILD=yes; fi
fi

if [ ! -f "$ISO" ] && [ "$BUILD" = no ]; then
  echo "ERROR: ISO not found: $ISO" >&2
  echo "Run without --no-build to build it (requires the builder image / sudo podman)." >&2
  exit 1
fi

copy_iso_out() {
  local build_dir="$1"
  mkdir -p "$ROOT_DIR/out"
  local iso_out=""
  local cand
  for cand in live-image-amd64.hybrid.iso binary.hybrid.iso *.hybrid.iso *.iso; do
    if [ -f "$build_dir/$cand" ]; then
      iso_out="$build_dir/$cand"
      break
    fi
  done
  if [ -n "$iso_out" ]; then
    cp -f "$iso_out" "$ROOT_DIR/out/portablepilot.iso"
    echo "ISO copied to $ROOT_DIR/out/portablepilot.iso"
  fi
}

configure_lb() {
  # $1 = build dir
  local build_dir="$1"
  mkdir -p "$build_dir/auto" "$build_dir/config/package-lists"

  # auto/config (live-build 3.x expects auto/config)
  if [ -f "$ROOT_DIR/live-build/auto/config" ]; then
    cp "$ROOT_DIR/live-build/auto/config" "$build_dir/auto/config"
  elif [ -f /live-build-auto-config/auto/config ]; then
    cp /live-build-auto-config/auto/config "$build_dir/auto/config"
  elif [ -f /project/live-build/auto/config ]; then
    cp /project/live-build/auto/config "$build_dir/auto/config"
  fi

  # package list (prefer repo config/portablepilot.list.chroot)
  if [ -f "$ROOT_DIR/config/portablepilot.list.chroot" ]; then
    cp "$ROOT_DIR/config/portablepilot.list.chroot" "$build_dir/config/package-lists/portablepilot.list.chroot"
  elif [ -f /project/config/portablepilot.list.chroot ]; then
    cp /project/config/portablepilot.list.chroot "$build_dir/config/package-lists/portablepilot.list.chroot"
  elif [ -f "$ROOT_DIR/live-build/config/package-lists/portablepilot.list.chroot" ]; then
    cp "$ROOT_DIR/live-build/config/package-lists/portablepilot.list.chroot" "$build_dir/config/package-lists/portablepilot.list.chroot"
  elif [ -f /portablepilot.list.chroot ]; then
    cp /portablepilot.list.chroot "$build_dir/config/package-lists/portablepilot.list.chroot"
  fi

  # Image contents: systemd units, overlay, provisioning scripts, udev/nftables/
  # opencode config (recreates the original staging from scripts/build-iso.sh).
  local inc="$build_dir/config/includes.chroot"
  mkdir -p "$inc/etc/systemd/system" "$inc/etc/udev/rules.d" "$inc/etc/nftables" \
           "$inc/etc/opencode" "$inc/etc/apt/sources.list.d" "$inc/usr/local/bin"
  cp -a "$ROOT_DIR/overlay/." "$inc/" 2>/dev/null || true
  cp -a "$ROOT_DIR/scripts/firstboot.sh" "$inc/usr/local/bin/portablepilot-firstboot"
  cp -a "$ROOT_DIR/scripts/network-bootstrap.sh" "$inc/usr/local/bin/portablepilot-network-bootstrap"
  if [ -f "$ROOT_DIR/scripts/setup-gpu-drivers.sh" ]; then
    cp -a "$ROOT_DIR/scripts/setup-gpu-drivers.sh" "$inc/usr/local/bin/portablepilot-setup-gpu"
  fi
  cp -a "$ROOT_DIR/scripts/opencode-autologin.sh" "$inc/usr/local/bin/portablepilot-opencode-autologin"
  cp -a "$ROOT_DIR/scripts/show-pair-link.sh" "$inc/usr/local/bin/portablepilot-show-link"
  cp -a "$ROOT_DIR/config/systemd/"*.service "$inc/etc/systemd/system/"
  cp -a "$ROOT_DIR/config/udev/"*.rules "$inc/etc/udev/rules.d/" 2>/dev/null || true
  cp -a "$ROOT_DIR/config/nftables/"*.nft "$inc/etc/nftables/" 2>/dev/null || true
  cp -a "$ROOT_DIR/config/apt/sources.list.d/"* "$inc/etc/apt/sources.list.d/" 2>/dev/null || true
  cp -a "$ROOT_DIR/config/opencode/opencode.json" "$inc/etc/opencode/opencode.json"
  mkdir -p "$inc/etc/systemd/resolved.conf.d"
  cp -a "$ROOT_DIR/config/resolved.conf.d/"*.conf "$inc/etc/systemd/resolved.conf.d/" 2>/dev/null || true
  mkdir -p "$inc/etc/NetworkManager/conf.d"
  cp -a "$ROOT_DIR/config/networkmanager.conf.d/"*.conf "$inc/etc/NetworkManager/conf.d/" 2>/dev/null || true

  # Chroot hooks (opencode autologin provisioning runs at build time).
  # live-build executes local chroot hooks from config/hooks/*.chroot.
  mkdir -p "$build_dir/config/hooks"
  cp -a "$ROOT_DIR/live-build/hooks/normal/." "$build_dir/config/hooks/" 2>/dev/null || true

  cd "$build_dir"
  # syslinux is the bootloader that works on Ubuntu noble live-build (grub-pc
  # produces a non-bootable ISO; grub2 El Torito fails reads on some hosts).
  lb config --mode ubuntu --distribution noble --architecture amd64 --archive-areas "main restricted universe multiverse" --bootloader syslinux --memtest none --debian-installer false
  # Use live-build's bundled isolinux theme (noble has no syslinux-themes-ubuntu).
  if [ -f config/binary ]; then
    sed -i 's/^LB_SYSLINUX_THEME=.*/LB_SYSLINUX_THEME="live-build"/' config/binary
  fi
  # Theme fixes for noble: dangling symlinks + missing c32 modules + casper cmdline
  local theme="/usr/share/live/build/bootloaders/isolinux"
  if [ -d "$theme" ]; then
    if [ -L "$theme/isolinux.bin" ] && [ ! -e "$theme/isolinux.bin" ]; then
      rm -f "$theme/isolinux.bin"
      for cand in /usr/lib/ISOLINUX/isolinux.bin "$build_dir/chroot/usr/lib/ISOLINUX/isolinux.bin"; do
        [ -f "$cand" ] && cp "$cand" "$theme/isolinux.bin" && break
      done
    fi
    if [ -L "$theme/vesamenu.c32" ] && [ ! -e "$theme/vesamenu.c32" ]; then
      rm -f "$theme/vesamenu.c32"
      for cand in /usr/lib/syslinux/modules/bios/vesamenu.c32 "$build_dir/chroot/usr/lib/syslinux/modules/bios/vesamenu.c32"; do
        [ -f "$cand" ] && cp "$cand" "$theme/vesamenu.c32" && break
      done
    fi
    for m in ldlinux.c32 libutil.c32 libcom32.c32; do
      if [ ! -e "$theme/$m" ]; then
        for cand in "/usr/lib/syslinux/modules/bios/$m" "$build_dir/chroot/usr/lib/syslinux/modules/bios/$m"; do
          [ -f "$cand" ] && cp "$cand" "$theme/$m" && break
        done
      fi
    done
    if [ -f "$theme/live.cfg.in" ]; then
      sed -i 's/boot=live/boot=casper/g' "$theme/live.cfg.in"
    fi
    # Auto-boot the menu (default: timeout0 = wait forever for a keypress)
    if [ -f "$theme/isolinux.cfg" ]; then
      sed -i 's/^timeout .*/timeout 50/' "$theme/isolinux.cfg"
    fi
  fi

  # Work around apt GPG/keyring issues in some container/VM environments
  mkdir -p config/chroot_apt/apt.conf.d
  cat > config/chroot_apt/apt.conf.d/99no-gpg-check <<'APTEOF'
Acquire::Check-Valid-Until "false";
APT::Get::AllowUnauthenticated "true";
Acquire::AllowInsecureRepositories "true";
Acquire::AllowDowngradeToInsecureRepositories "true";
APTEOF
}

if [ "$BUILD" = yes ]; then
  if [ "$IN_CONTAINER" -eq 1 ]; then
    # Inside the builder container: rebuild cleanly.
    rm -rf live-build out
    mkdir -p live-build
    configure_lb "$PWD/live-build"
    sudo lb build
    copy_iso_out "$PWD/live-build"
  else
    # On host/VM: build in out/live-build so repo sources stay intact.
    rm -rf "$ROOT_DIR/out/live-build"
    mkdir -p "$ROOT_DIR/out/live-build"
    configure_lb "$ROOT_DIR/out/live-build"
    sudo lb build
    copy_iso_out "$ROOT_DIR/out/live-build"
  fi
fi

[ -f "$ISO" ] || {
  echo "ERROR: ISO not found: $ISO" >&2
  echo "The live-build config may be incomplete, or the build failed." >&2
  exit 1
}

if [ "$NO_BOOT" = 1 ]; then
  echo "Build complete: $ISO"
  exit 0
fi

exec "$ROOT_DIR/scripts/run-qemu.sh" "$ISO"
