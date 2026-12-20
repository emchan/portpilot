# PortablePilot architecture

## Base image
- **Lubuntu minimal** live image built with `live-build` (hybrid ISO: GPT+ESP+MBR, BIOS+UEFI).
- Same artifact boots as: USB (dd), QEMU (`-cdrom`), VirtualBox (optical).

## Partitions (USB)
1. `p1` ESP (FAT32, ~512M) – bootloaders.
2. `p2` live system (squashfs, read-only).
3. `p3` `OPENCODE_PERSIST` (ext4, optional LUKS) – persistent data.

The system is identified by the boot device; persistence is mounted **only** from
the same physical USB device (allowlist by boot-disk parent). No other block
devices are mounted.

## No-internal-storage policy (defense in depth)
1. `firstboot`/`persist-mount` resolves the boot disk and mounts only the labeled
   persist partition on that disk.
2. udev rule `/etc/udev/rules.d/99-no-internal-mount.rules`: non-USB block devices
   (`ID_BUS!="usb"`, excluding boot device) set `UDISKS_IGNORE=1`, `UDISKS_AUTO=0`.
3. `udisks2` masked; gvfs volume monitors disabled.
4. No fstab entries for internal disks; generic swap discovery disabled.
5. Boot verification: log `lsblk -o NAME,TRAN,TYPE,MOUNTPOINTS`; warn if any non-USB
   device is mounted.

## Boot sequence (systemd)
1. `persist-mount.service` – mount `OPENCODE_PERSIST` from boot USB; set up bind mounts.
2. `gpu-setup.service` – detect GPU (PCI vendor) and install/load appropriate driver.
3. `network-bootstrap.service` – check connectivity; if offline, launch `nmtui` on tty1.
4. `llm-server.service` – run `llama-server` as `opencode`, serving the GGUF on `127.0.0.1:8080`.
5. `getty@tty3` auto-login – log in as `opencode`; `~/.profile` (and
   `/etc/profile.d/zz-portablepilot-opencode.sh`) execs the OpenCode TUI, which starts the
   single shared OpenCode service (TUI-owned).
6. `opencode-pair.service` (oneshot/helper) – run `opencode pair --remote --yes` against that
   same shared service to mint/display the remote link; output captured to
   `/persist/opencode-pair.txt` and console.
7. `zswap-off.service` – explicitly disables zswap on the appliance. The ISO also ships
   `opencode` with sudo and the default password `opencode`, and keeps sshd disabled.

> Note: there is intentionally no separate `opencode serve` unit; a second server for the
> same user causes port/config conflicts. Keep pair one-shot and re-run it if links expire.

## GPU detection
- `lspci -Dnnd ::03xx` vendor IDs: Intel `8086`, AMD `1002`, NVIDIA `10de`.
- Intel/AMD: Mesa + firmware + Vulkan pre-baked (works offline). Load `i915`/`amdgpu`.
- NVIDIA: pre-baked driver packages matching the pinned kernel in a local on-stick repo/cache;
  install on first boot when `10de` detected (or preinstalled in image). Respect Secure Boot (MOK).
- QEMU/VirtualBox virtual GPUs: use modesetting/virtio; skip NVIDIA path.
- Compute: Vulkan path for portability; NVIDIA CUDA userspace optional for llama.cpp offload.

## Local LLM
- Runtime: `llama.cpp` `llama-server` (OpenAI-compatible `/v1`).
- Model: `/persist/models/bonsai-27b-1bit.gguf` (confirm GGUF/quant name).
- Bind: `127.0.0.1:8080` (loopback only).
- OpenCode default provider points at `http://127.0.0.1:8080/v1` (see `config/opencode/opencode.json`).

## OpenCode config
- Default model/provider set to local llama.cpp endpoint.
- No cloud provider API keys shipped.
- Config lives on persisted home (`/persist/home/opencode/.config/opencode/`).

## Podman & caches
- Podman graphroot bind-mounted to `/persist/containers`.
- apt archives bind-mounted to `/persist/cache/apt`; optional local `file://` repo for pre-baked debs.
- pip cache: `PIP_CACHE_DIR=/persist/cache/pip`; optional `/persist/wheels` wheelhouse.
- Hugging Face: `HF_HOME=/persist/hf`, `HUGGINGFACE_HUB_CACHE=/persist/hf/hub`, bind-mount into containers as needed.

## Network / firewall
- `nmtui` (NetworkManager) for interactive Wi-Fi selection when offline.
- nftables egress allowlist: loopback, DNS, DHCP, package mirrors, OpenTunnel relay (for `pair --remote`).
  Deny other outbound to enforce "local LLM only".

## Open decisions
1. Bonsai 27B 1-bit exact artifact (GGUF filename/quant) and llama-server flags.
2. Remote access: keep `pair --remote` (OpenTunnel, internet) as requested vs LAN-only.
3. NVIDIA fully-offline guarantee: pre-bake exact driver+kernel pair.
4. Encrypt `OPENCODE_PERSIST` with LUKS.
5. Confirm opencode v2 provider/model schema for pinned build (`opencode models`).
