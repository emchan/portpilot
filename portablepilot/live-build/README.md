# live-build config

This directory holds the Debian/Ubuntu `live-build` configuration for the PortablePilot image.

## TODO (to make buildable)

- Add `auto/config` (lb config) for Lubuntu minimal, amd64, hybrid ISO.
- Add hooks under `hooks/normal/` to:
  - create `opencode` user (uid 1000) and set up home on `/persist/home/opencode`
  - install OpenCode v2 binary to `/usr/local/bin/opencode`
  - install `llama-server` (llama.cpp) to `/usr/local/bin/llama-server`
  - enable systemd units (`persist-mount`, `gpu-setup`, `network-bootstrap`, `llm-server`, `opencode-serve`, `opencode-pair`)
  - mask `udisks2.service` and disable swap discovery
  - install/configure nftables rules
  - seed local apt repo / pre-baked NVIDIA driver debs
- Add `includes.chroot/` wiring (or let `scripts/build-iso.sh` sync it).
- Pin kernel version to match pre-baked NVIDIA driver.
