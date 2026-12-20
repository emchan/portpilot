# PortablePilot

Bootable Lubuntu-minimal USB/ISO image for hardware-debug workstations.

## What it provides

- **OpenCode v2** preinstalled, running as the `opencode` user on boot
- Remote access via `opencode pair --remote --yes` (OpenTunnel)
- Local LLM: **Bonsai 27B 1-bit** served from the USB stick (OpenAI-compatible endpoint on `127.0.0.1:8080`)
- OpenCode configured to use the local LLM by default (no cloud providers)
- **Podman** with persistent container storage on the USB
- Persistent caches on USB: apt (`/var/cache/apt`), pip, Hugging Face (`HF_HOME`)
- GPU auto-detection (NVIDIA / AMD / Intel) with driver install on boot
- Network bootstrap: if no network is detected, launches a text Wi-Fi selector (`nmtui`)
- **Hardware-debug safe**: internal disks are never mounted (udev + allowlist-by-boot-device)
- Boot targets: bare metal (UEFI/BIOS), QEMU, VirtualBox (hybrid ISO)

## Layout

```
portablepilot/
├── README.md
├── run.sh                       # Build the ISO and boot it in QEMU
├── docs/
│   └── architecture.md          # Design notes and decisions
├── scripts/
│   ├── build-iso.sh             # Build the hybrid ISO (live-build)
│   ├── run-qemu.sh              # Boot the ISO in QEMU with a persist disk
│   ├── flash-usb.sh             # Write ISO to USB and create persist partition
│   ├── firstboot.sh             # Mount persist partition, set up bind mounts
│   ├── opencode-autologin.sh    # Provision opencode user, tty auto-login, zswap, pair
│   ├── setup-gpu-drivers.sh     # Detect GPU and install/load drivers
│   └── network-bootstrap.sh     # Bring up Wi-Fi picker when offline
├── config/
│   ├── opencode/opencode.json   # Default OpenCode config (local LLM)
│   ├── systemd/                 # systemd units (pair/llm/persist/network/gpu)
│   ├── udev/                    # Rules to prevent internal-disk mounts
│   ├── nftables/                # Egress policy (local LLM + packages + tunnel only)
│   └── apt/sources.list.d/      # Optional local on-stick repo
├── overlay/                     # Files copied into the live image
│   └── etc/profile.d/portablepilot.sh
├── live-build/                  # live-build config / package lists / hooks
│   ├── package-lists/portablepilot.list.chroot
│   └── hooks/normal/0100-opencode-autologin.hook.chroot
└── models/                      # Model placement notes (GGUF not committed)
```

## Quick start (build)

```bash
# 1) Build the hybrid ISO (requires live-build/debootstrap on an Ubuntu host)
./scripts/build-iso.sh

# 2) Flash to USB (creates the persistent partition)
sudo ./scripts/flash-usb.sh /dev/sdX out/portablepilot.iso

# 3) (Optional) Copy the model onto the persist partition
#    mount the OPENCODE_PERSIST partition and place:
#      models/bonsai-27b-1bit.gguf
```

## Quick start (test in QEMU)

```bash
./run.sh                 # prompt to rebuild if an ISO already exists, then boot
./run.sh --no-build     # boot an existing out/portablepilot.iso
./run.sh --rebuild      # rebuild without prompting
```

`scripts/run-qemu.sh` keeps a sparse `out/persist.img` (32G by default) so the
persist partition survives reboots. Override with `MEM`, `CPUS`, `PERSIST_IMG`,
`PERSIST_SIZE`, `ISO` or `DISPLAY_MODE` (`auto|gtk|sdl|curses|none`).

## Persistence layout (on `OPENCODE_PERSIST` partition)

- `home/opencode/`            -> bind-mounted to `/home/opencode`
- `containers/`               -> bind-mounted to `/var/lib/containers` (podman)
- `cache/apt/`                -> bind-mounted to `/var/cache/apt`
- `cache/pip/`                -> `PIP_CACHE_DIR`
- `hf/`                       -> `HF_HOME` / Hugging Face cache (bind-mount into containers)
- `models/`                   -> GGUF models (e.g. `bonsai-27b-1bit.gguf`)

## Safety note

This image is intended for hardware debug. The boot scripts only mount the
`OPENCODE_PERSIST` partition from the same USB device the system booted from,
and udev rules mark non-USB block devices as ignored for automount. Verify with
`lsblk -o NAME,TRAN,TYPE,MOUNTPOINTS` after boot.
