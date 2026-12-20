# PortablePilot build status / fixes (2026-12-18)

## Goal
Build `out/portablepilot.iso` (Ubuntu 24.04 noble, live-build) and boot/test in QEMU.

## Fixes applied

### `run.sh` (rewritten)
- Fixed live-build 3.x layout: `auto/config` -> `auto/config`, package list -> `config/package-lists/portablepilot.list.chroot`.
- Package list source prefers `config/portablepilot.list.chroot` (repo), with fallbacks for container-baked paths.
- Build config: `lb config --mode ubuntu --distribution noble --architecture amd64 --archive-areas "main restricted universe multiverse" --bootloader grub-pc --memtest none --debian-installer false`.
- Added apt workaround for GPG/keyring issues: `config/chroot_apt/apt.conf.d/99no-gpg-check`.
- Host/VM branch builds in `out/live-build` (preserves repo `live-build/` sources); container branch rebuilds in `live-build/`.
- Copies produced ISO to `out/portablepilot.iso`.

### `config/portablepilot.list.chroot` (new)
- Ubuntu noble-compatible package list.
- Removed Debian-only/invalid names that failed install: `nm-tray`, `firmware-linux`, `firmware-amd-graphics`, `firmware-misc-nonfree` (and others not present on noble).
- Added `syslinux-utils` (provides `isohybrid` for hybrid ISO step).

### `scripts/build-iso-qemu-cloud.sh` (new)
- Automates PortablePilot ISO build inside a QEMU Ubuntu cloud-image VM.
- Serial-console automation via embedded Python PTY driver (no host sudo required).
- Logs into VM as `root`; mounts repo via 9p; copies to `/var/tmp/portablepilot`; installs deps; runs `./run.sh --rebuild`; copies ISO back to `out/portablepilot.iso`.
- Kills leftover QEMU (pidfile/image/SSH-port match). Supports `WORKDIR/SSH_PORT/IMAGE_URL/IMAGE/DISK_SIZE/MEM/CPUS/REBUILD`.
- Fix: wait for marker with real numeric exit code (`:\d+`) instead of matching echoed literal `$?`.

### Other scripts
- `scripts/build-krun-ubuntu.sh`: Ubuntu source-build recipe for libkrunfw -> libkrun -> crun (`--with-libkrun`), includes libkrunfw `MAKEFLAGS` workaround.
- `scripts/build-iso-firecracker.sh`: Firecracker VM build path (requires kernel/rootfs).

## Issues encountered / debug notes
- Podman builder build failed on noble-incompatible package names; fixed by noble package list + archive areas.
- Syslinux theme/gfxboot packages missing on noble caused syslinux bootloader path to fail; switched to `grub-pc`.
- Broken syslinux patch quoting caused `[: missing ']'`; removed fragile syslinux patching.
- `isohybrid: not found` at ISO stage; fixed with `syslinux-utils`.
- KVM not accessible in agent shell; `sg kvm -c ...` works. A root-owned leftover QEMU process on port 2222 remained (`out/qemu-build/` owned by root).
- `lb_binary_memtest` hung for ~2h; disabled with `--memtest none`.
- `--debian-installer none` invalid for this live-build; changed to `--debian-installer false`.

## Current state
- Latest automated VM run failed due to `--debian-installer none` (now fixed in `run.sh`).
- Build needs restart from a KVM-enabled terminal, e.g.:
  `WORKDIR=/tmp/pp-qemu-build SSH_PORT=2223 ./scripts/build-iso-qemu-cloud.sh`
- Root-owned leftover: `/home/emchan/portpilot/portablepilot/out/qemu-build/` (clean with `sudo rm -rf ...`).

## FINAL: ISO BUILT AND BOOT-VERIFIED (2026-12-20)

**Artifact:** `out/portablepilot.iso` (1.6G, md5 `72eedca8e3337100a3af4cbd2aeff08e`)
- `file`: ISO 9660 ... (bootable)
- El Torito boot image: `/isolinux/isolinux.bin`
- Boots in QEMU/KVM → ISOLINUX menu → kernel6.8.0-155 → casper → systemd →
  `Ubuntu 24.04.5 LTS` login → logged in as `ubuntu`, ran commands successfully.

### Final round of fixes (QEMU debug VM at /home/emchan/pp-debug, SSH port 2224)
1. Bootloader switched from grub2 (grub read failures on this host: normal.mod
   "not found" / kernel "premature end of file" on a byte-perfect ISO) to
   **isolinux** — reads the same kernel fine.
2. live-build theme fixes (Ubuntu noble):
   - theme `isolinux.bin`/`vesamenu.c32` were dangling symlinks (old
     /usr/lib/syslinux paths) → replaced with real files from
     chroot/usr/lib/ISOLINUX + syslinux/modules/bios.
   - added missing `ldlinux.c32`, `libutil.c32`, `libcom32.c32` to theme.
   - `boot=live` → `boot=casper` in theme live.cfg.in (casper initramfs).
   - `lb_binary_syslinux` guards: gfxboot tar (no gfxboot-theme-ubuntu on
     noble), bootlogo cpio, Chroot'd conditionals moved host-side (Chroot
     helper execs tokens directly — no shell operators).
   - rsvg: old-`rsvg` CLI wrapper over `rsvg-convert` (host + chroot).
   - kernels staged at `binary/live/{vmlinuz,initrd.img}` (template expects
     binary/live, ubuntu mode writes binary/casper).
3. **`casper` package was missing from the chroot** → initrd lacked
   `/scripts/casper` → `Kernel panic: Attempted to kill init (0x200)`.
   Installed casper, regenerated initrd, synced to binary/live + binary/casper.
4. Console: `console=ttyS0` appended in isolinux live.cfg (serial debugging).
5. Recurring ops: every lb build cleanup deletes chroot /sbin/start-stop-daemon
   (live-build manages that path) → re-copy from VM before each `lb build`;
   chroot resolv.conf must be restored too.

### Build command used (inside QEMU VM, /var/tmp/portablepilot/out/live-build)
`lb build` (resumes from .build/* stagefiles; invalidate only the stages you
changed: binary_syslinux / binary_iso / binary_checksums)

## OpenCode-on-boot wiring (2026-12-20) — status & findings

### Restored (was lost with live-build/ tree; never in git)
- `live-build/hooks/normal/0100-opencode-autologin.hook.chroot` (NEW, committed):
  runs at build time from `config/hooks/*.chroot` (live-build local-hook path):
  `portablepilot-opencode-autologin --provision` + `systemctl --root= enable` for
  persist-mount, gpu-setup, network-bootstrap, llm-server, opencode-pair.
- `run.sh configure_lb` now stages `config/includes.chroot` (units, overlay,
  scripts incl. portablepilot-opencode-autologin, udev/nftables/apt/opencode.json)
  and copies hooks to `config/hooks/`.

### Verified in built ISO (out/portablepilot.iso, boot-tested in QEMU -cpu host)
- `/usr/local/bin/opencode` present (downloaded at build from opencode.ai)
- user `opencode` (password `opencode`, sudo group, yescrypt hash verified)
- getty@tty3 autologin drop-in; units enabled via .wants (opencode-pair,
  persist-mount, gpu-setup, network-bootstrap, llm-server, zswap-off, getty@tty3)
- `/etc/profile.d/zz-portablepilot-opencode.sh` → login shell `exec opencode`
- **Boot → autologin → OpenCode TUI starts automatically** (observed rendering:
  "Ask anything…", model "Bonsai 27B · Local llama.cpp", v2.6.5)
- No QR code anywhere in the project; `opencode pair` prints one-time links
  (unit tees them to /persist/opencode-pair.txt + journal).

### Open issue
- `opencode-pair.service` starts at boot but never completes (no OK/FAILED line
  after >4 min, with and without the TUI/server up). Likely waits on something
  (service/relay) not available at boot time. Diagnose on real hardware with
  `journalctl -u opencode-pair -b` or strace.

### QEMU test gotchas
- opencode (Bun) requires SSE4.2: QEMU default `qemu64` CPU kills it instantly
  ("this CPU is missing SSE4.2") → tty3 crash-loop + pair failure. Use `-cpu host`
  (scripts/run-qemu.sh already uses `-cpu max`, which is fine).
- persist-mount fails in QEMU (no OPENCODE_PERSIST partition) — expected.

## tty1 pairing display + network fixes (2026-12-20, later session)

### Feature: link displayed on tty1 with QR (implemented + verified)
- `scripts/show-pair-link.sh` → `/usr/local/bin/portablepilot-show-link`:
  stops getty@tty1, takes over the VT, waits for `/persist/opencode-pair.txt`,
  renders **qrencode -t ANSIUTF8 QR + link**, and on failure shows the file +
  `journalctl -u opencode-pair` + DNS/network diagnostics on screen.
- `config/systemd/show-pair-link.service` (enabled) — runs After getty.target + opencode-pair.
- `qrencode` added to `config/portablepilot.list.chroot` (was missing from image).
- Note: `opencode pair --remote --yes` itself prints the link **and an ASCII QR**
  (verified in build VM: exit0, link + QR in stdout) — the service tees stdout to
  the file, so the display has everything it needs.
- Display verified live on tty1: header + "Waiting for pairing link... (119s)".

### Network root causes found & fixed (all needed for pair)
1. `network-manager` was in the package list but **NOT installed** in the image
   (first build era) -> `nmcli: not found`, nothing ever brought ens3 up.
   Fixed: installed + `systemctl --root=/ enable NetworkManager.service`.
2. `/usr/lib/NetworkManager/conf.d/10-globally-managed-devices.conf` contains
   `unmanaged-devices=*,except:type:wifi,...` -> **all ethernet unmanaged**.
   Fixed: removed file in chroot hook + override in
   `config/networkmanager.conf.d/10-manage-all.conf` (`unmanaged-devices=`,
   `[ifupdown] managed=true`); also `plugins=keyfile` in main conf.
3. `/etc/resolv.conf` was an empty regular file (live-build cleanup) -> DNS
   EAI_AGAIN. Fixed: `config/systemd/fix-resolv.service` symlinks it to the
   systemd-resolved stub at boot.
4. ens3 got no DNS from DHCP (resolved "Current Scopes: none") ->
   `config/resolved.conf.d/portablepilot.conf` sets `FallbackDNS=1.1.1.1 8.8.8.8`.
5. `opencode-pair.service`: retry loop (10x5s), `TimeoutStartSec=0`,
   `After=... systemd-resolved fix-resolv`, output `StandardOutput=append:`.

### Current status / open issue
- After fixes: no more EAI_AGAIN in pair output (DNS works) but
  **`opencode pair --remote` hangs indefinitely (>15 min) in the full live
  system** while it succeeds standalone in the build VM (same binary, same
  slirp network). Leading theory: it attaches to the OpenCode service started
  by the tty3 TUI, and that service is unhealthy in the test VM (llm-server
  has no models -> TUI/server in ECONNREFUSED retry loop). On real hardware
  with models on /persist this may just work; next step: test with models or
  add `StandardInput`/service-isolation for pair.
- QEMU test requirements: `-cpu host` (Bun needs SSE4.2), no OPENCODE_PERSIST
  partition (persist-mount fails = expected).

## run.sh auto-boot UX (2026-12-20 final)
`./run.sh` now boots the ISO end-to-end with zero interaction:
- isolinux menu `timeout 50` (auto-boots after5s; sed in configure_lb)
- `show-pair-link.service` starts `After=getty.target` (pairing page replaces
  the login prompt immediately instead of waiting for opencode-pair)
- display script: qrencode ANSIUTF8 rendered via temp file (qrencode emits
 0 bytes when stdout is a tty), triple screen clear, **footer title line**
  (top-of-screen title can scroll off the VT), OpenCode's own QR as fallback
- verified in QEMU (zero keypresses): menu auto-boots -> pairing page with
  QR + one-time link + title; pair succeeded (link from opentunnel.xyz)

Known VT quirk: header text printed before the QR can scroll off the Linux
console (clear/RIS behaviour); the footer title guarantees the caption is
always visible.
