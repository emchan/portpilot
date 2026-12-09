# ROCm HW test scripts (this directory)

Scripts to install ROCm tooling and run basic bandwidth/health checks on Ubuntu (tested context: Ubuntu 24.04 “noble”, AMD iGPU/APU like Phoenix/RDNA3 class).

## Files

- `install_rocm.sh` — Combined installer: installs ROCm on Ubuntu (AMD `amdgpu-install` for noble, latest installer `.deb`) then attempts to install ROCm bandwidth/validation tools via APT and optionally build `rocBandwidthTest` from source. Adds user to `video`/`render` groups and prints verification steps. Reboot recommended after install.
- `install_bandwidth_package.sh` — Best-effort install of ROCm bandwidth/validation packages via APT (e.g. `rocbandwidthtest`, `rocm-bandwidth-test`, `rocm-validation-suite`, `rvs`) if available in configured repos.
- `test-rocm-bandwidth.sh` — Runs a quick test sweep and prints a summary table: system info, ROCm/GPU detection, CPU-CPU memory copy benchmark, and notes about CPU-GPU/GPU-GPU (needs `rocBandwidthTest` for accurate numbers). Attempts size-focused CPU-GPU notes around reported VRAM when possible.
- `check_vulkan.sh` — Read-only Vulkan capability check: AMD GPU and DRM render nodes, Vulkan loader and driver packages, ICD manifests and the driver libraries they reference, environment overrides, and a `vulkaninfo --summary` device report when `vulkan-tools` is installed. It also reports hardware capabilities: GPU compute units (via `rocminfo`/`clinfo`), memory clock, Vulkan memory heaps (dedicated VRAM vs shared host memory) with budgets and the largest single allocation, and datatype-related device features/extensions (fp16/bf16/fp8/int8/int64, 16-bit storage, cooperative matrix). Prints `[OK]`/`[WARN]`/`[FAIL]`, summarizes failures with remediation, and exits `0` (OK), `1` (warnings) or `2` (failures).

## Typical usage

### 1) Install ROCm + bandwidth tools (Ubuntu noble)
```bash
sudo bash ./install_rocm.sh
sudo reboot
```
After reboot:
```bash
rocminfo
rocm-smi
```

### 2) Verify ROCm install (optional but recommended)
```bash
bash ./check_rocm_install.sh
```

### 3) Check Vulkan capability (optional)
```bash
bash ./check_vulkan.sh
```
Installs nothing; for the full device report install `vulkan-tools` (`sudo apt install vulkan-tools`).

### 4) (Optional) Install bandwidth/validation tools
Requires ROCm repos configured.
```bash
sudo bash ./install_bandwidth_package.sh
```

### 5) Run bandwidth test helper
```bash
bash ./test-rocm-bandwidth.sh
```

## Notes

- `install_rocm.sh` detects an existing ROCm install (via `/opt/rocm` and installed `rocm*`/`amdrocm*` packages) and asks whether to **purge it** before installing. Answer `y` to run a best-effort purge (removes detected packages plus leftover `/opt/rocm*` trees and ROCm/AMDGPU apt repo files). Control it non-interactively with `PURGE_EXISTING_ROCM=yes` or `PURGE_EXISTING_ROCM=no`.
- When it finishes, `install_rocm.sh` prints whether the install succeeded or failed (unexpected aborts are reported too). After a successful install it runs `check_rocm_install.sh` as post-install verification (with `/opt/rocm/bin` added to PATH): warnings keep exit code 0, verification failures exit with code 2.
- All `install_rocm.sh` output (including apt/amdgpu-install output and the verification run) is also written to `./install_rocm.log` in the current directory (falling back to `${TMPDIR:-/tmp}/install_rocm.log` if that is not writable). When logging, the installer runs under a pseudo-terminal (`script(1)`) so apt/dpkg/curl/git keep their live progress output instead of block-buffering on a pipe (the pty typescript is cleaned up afterwards); if `script` is unavailable it falls back to a `tee` pipeline with `stdbuf` line-buffering. Override the path with `ROCM_INSTALL_LOG=/path/to/file`, or set `ROCM_INSTALL_LOG=none` to disable logging and keep plain terminal output. The log is set to mode `0644` and, under `sudo`, chowned to the invoking user so it stays readable by them.
- `install_rocm.sh` runs the same read-only BAR/IP-discovery checks as AMD's `amd-ip-discovery` helper right after the `lspci` GPU listing (before installing anything), and again whenever BAR/IP-discovery warnings appear. It prints a per-GPU table: BDF, device ID, BAR0 size, VRAM (from BAR5), required BAR0 size (`VRAM - 64 KiB + 12`), and the verdict (including binary/discovery-table signature and checksum validation when BAR0 is large enough).
- If those early checks fail, the installer warns you and asks `Stop the installer now? [Y/n]` (default = stop) on regular GPUs. In non-interactive runs it stops automatically. Set `FALLBACK_GENERIC_ROCM=yes` to continue anyway with a generic ROCm install. On AMD APU/iGPU systems (known iGPU BAR0 limitation) it defaults to continuing instead: the prompt becomes `Continue with the installer? [Y/n]` (default = yes) and non-interactive runs continue, unless you explicitly set `FALLBACK_GENERIC_ROCM=no`.
- The BIOS advice is adaptive: it reads BAR0's assigned address and checks for a `resource0_resize` file. If BAR0 is already above 4G and the device exposes no resizable-BAR capability, it no longer tells you to enable those BIOS options; it suggests updating BIOS/kernel, reducing the iGPU UMA frame buffer, or continuing with `FALLBACK_GENERIC_ROCM=yes` if `rocminfo` already sees the GPU.
- On AMD APU/iGPU systems (e.g. Radeon 780M), a `Bar size smaller than needed for binary header` result is treated as a **known limitation**, not a failure: the iGPU reports its UMA frame buffer as VRAM, which cannot fit in the fixed BAR0 aperture no matter how the BIOS is configured. The diagnostics print `WARN` instead of `FAIL` (so the installer does not stop), and AMD's own release notes state the installation can still succeed. If `rocminfo` already lists the GPU, continue with `FALLBACK_GENERIC_ROCM=yes` or use `amdgpu-install --gfxversion=<target>` directly. Detection can be overridden with `ASSUME_APU_IGPU=yes|no`.
- Early in the run, `install_rocm.sh` prints the detected CPU (model, vendor, logical CPUs), memory, kernel/architecture and virtualization, then the detected AMD GPU(s) with BAR0 size, Above-4G placement and resizable-BAR capability, labeled as integrated (iGPU/APU) or discrete (dGPU), plus the known issues for APU/iGPU hardware.
- On APUs/iGPUs the installer offers `amdgpu-install --gfxversion=gfx1103` (AMD's targeted package set) instead of generic ROCm packages, defaulting to yes -- but only when `amdrocm-gfx1103` actually exists in the configured repositories (it does not in every ROCm repo; then it warns and uses the generic packages). Control it with `GFX_OVERRIDE=yes|no` and `GFX_OVERRIDE_TARGET=<gfx target>`; if the targeted install fails it falls back to the generic package set.
- If the AMDGPU/ROCm apt repo lists or keyring are missing (e.g. removed by an earlier purge), `install_rocm.sh` restores them by reinstalling the `amdgpu-install` package before continuing, so `amdrocm`/`rocm` packages can be resolved again.
- ROCm support for laptop/iGPU APUs can be version/kernel sensitive; verify against AMD documentation for your ROCm release.
- `check_rocm_install.sh` is a read-only health check (paths, packages, version, binaries, kernel driver, `/dev/kfd` and render nodes, user groups, `rocminfo`/`rocm-smi`, and AMD GPU BAR sizing). It prints `[OK]`/`[WARN]`/`[FAIL]` and exits `0` (OK), `1` (warnings) or `2` (failures). Run it with `sudo` to evaluate VRAM vs BAR0; on APU/iGPU systems a small BAR0 is reported as a known limitation, not a failure. `PCI_SYSFS_DIR` and `ASSUME_APU_IGPU=yes|no` can override the sysfs tree and APU detection.
- `test-rocm-bandwidth.sh` reports **dedicated VRAM** (best effort via `rocm-smi`) and **total system memory** in its summary table.
- If `rocBandwidthTest` is not installed, CPU-GPU and GPU-GPU numeric bandwidth tests will be skipped/not available.
- Both installers are AI-generated and provided “as is”; review them before running with `sudo`. See `## Caveats`.
- `install_bandwidth_package.sh` detects existing `rocBandwidthTest` installs and asks to purge them (`PURGE_EXISTING_BW=yes|no` for non-interactive use).

## Caveats

- These are helper scripts, not an official AMD installer flow beyond what they automate. Review before running on production systems.
