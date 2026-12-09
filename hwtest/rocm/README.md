# ROCm HW test scripts (this directory)

Scripts to install ROCm tooling and run basic bandwidth/health checks on Ubuntu (tested context: Ubuntu 24.04 “noble”, AMD iGPU/APU like Phoenix/RDNA3 class).

## Files

- `install_rocm.sh` — Combined installer: installs ROCm on Ubuntu (AMD `amdgpu-install` for noble, latest installer `.deb`) then attempts to install ROCm bandwidth/validation tools via APT and optionally build `rocBandwidthTest` from source. Adds user to `video`/`render` groups and prints verification steps. Reboot recommended after install.
- `install_bandwidth_package.sh` — Best-effort install of ROCm bandwidth/validation packages via APT (e.g. `rocbandwidthtest`, `rocm-bandwidth-test`, `rocm-validation-suite`, `rvs`) if available in configured repos.
- `test-rocm-bandwidth.sh` — Runs a quick test sweep and prints a summary table: system info, ROCm/GPU detection, CPU-CPU memory copy benchmark, and notes about CPU-GPU/GPU-GPU (needs `rocBandwidthTest` for accurate numbers). Attempts size-focused CPU-GPU notes around reported VRAM when possible.
- `check_vulkan.sh` — Read-only Vulkan capability check: AMD GPU and DRM render nodes, Vulkan loader and driver packages, ICD manifests and the driver libraries they reference, environment overrides, and a `vulkaninfo --summary` device report when `vulkan-tools` is installed. It also reports hardware capabilities: GPU compute units (via `rocminfo`/`clinfo`), memory clock, Vulkan memory heaps (dedicated VRAM vs shared host memory) with budgets and the largest single allocation, and datatype-related device features/extensions (fp16/bf16/fp8/int8/int64, 16-bit storage, cooperative matrix). When `memory_test_vulkan.sh` is next to it, it also runs that probe in `--quick` mode (real allocation test plus one 256 MiB bandwidth measurement) so the check finishes in a couple of seconds. Prints `[OK]`/`[WARN]`/`[FAIL]`, summarizes failures with remediation, and exits `0` (OK), `1` (warnings) or `2` (failures).
- `memory_test_vulkan.sh` — Advanced Vulkan memory tests: probes the largest real allocation on the dedicated (device-local) and shared host (host-visible) heaps, then sweeps buffer sizes (64 B, 4 KiB, 64 KiB, 256 KiB, 512 KiB, 1 MiB, 4 MiB, 16 MiB, 32 MiB, 64 MiB, 128 MiB, 256 MiB) measuring buffer copy (read+write), the read and write streams of the copy, and fill (pure write), plus CPU read/write through mapped host memory. The dedicated-memory figure at each size is the reference and shared-heap results are shown as signed degradation from it. `--quick` runs a single 256 MiB size. Env: `VK_ALLOC_TEST_MAX_MB`, `VK_BW_MAX_MB`, `VK_BW_ITERS`, `VK_SIZES`; requires `cc` and `libvulkan-dev`. Prints `[OK]`/`[WARN]`/`[FAIL]`, summarizes failures with remediation, and exits `0` (OK), `1` (warnings) or `2` (failures).
- `memory_test_hip.sh` — HIP counterpart of `memory_test_vulkan.sh`: prints the gfx target, integrated/discrete type, compute units, clocks and theoretical peak bandwidth, probes the largest `hipMalloc` (dedicated VRAM) and mapped `hipHostMalloc` (shared host memory) allocation, then sweeps the same buffer sizes measuring copy (read+write), read, write and fill kernels on both heaps plus CPU mapped read/write. Shared-heap averages are reported as degradation from the dedicated heap. `--quick` runs a single 256 MiB size. Env: `HIP_ALLOC_TEST_MAX_MB`, `HIP_BW_MAX_MB`, `HIP_BW_ITERS`, `HIP_SIZES`, `HIPCC`, `HIPCC_FLAGS`; requires `hipcc` and the HIP headers.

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

### 4) Advanced Vulkan memory tests (optional)
Runs the full allocation probe and bandwidth size sweep (needs `cc` and `libvulkan-dev`):
```bash
bash ./memory_test_vulkan.sh
# or a fast single-size run:
bash ./memory_test_vulkan.sh --quick
```

### 5) Advanced HIP memory tests (optional)
HIP counterpart of the Vulkan probe (needs `hipcc` and the HIP headers):
```bash
bash ./memory_test_hip.sh
# or a fast single-size run:
bash ./memory_test_hip.sh --quick
```

### 6) (Optional) Install bandwidth/validation tools
Requires ROCm repos configured.
```bash
sudo bash ./install_bandwidth_package.sh
```

### 7) Run bandwidth test helper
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
- `check_rocm_install.sh` is a read-only health check (paths, packages, version, binaries, optional bandwidth test tools like `rocBandwidthTest`/BabelStream, kernel driver, `/dev/kfd` and render nodes, user groups, `rocminfo`/`rocm-smi`, and AMD GPU BAR sizing). It prints `[OK]`/`[WARN]`/`[FAIL]` and exits `0` (OK), `1` (warnings) or `2` (failures). Run it with `sudo` to evaluate VRAM vs BAR0; on APU/iGPU systems a small BAR0 is reported as a known limitation, not a failure. `PCI_SYSFS_DIR` and `ASSUME_APU_IGPU=yes|no` can override the sysfs tree and APU detection.
- `test-rocm-bandwidth.sh` reports **dedicated VRAM** (best effort via `rocm-smi`) and **total system memory** in its summary table.
- If `rocBandwidthTest` is not installed, CPU-GPU and GPU-GPU numeric bandwidth tests will be skipped/not available.
- Both installers are AI-generated and provided “as is”; review them before running with `sudo`. See `## Caveats`.
- `install_bandwidth_package.sh` detects existing `rocBandwidthTest` installs and asks to purge them (`PURGE_EXISTING_BW=yes|no` for non-interactive use).

## Example results (Radeon 780M / Phoenix3, Ubuntu 24.04)

Measured with `check_vulkan.sh` (capabilities) and `memory_test_vulkan.sh` (bandwidth) on an AMD Ryzen 7 260 APU (16 CPU threads, 46.8 GiB RAM, Ubuntu 24.04.5, Mesa 25.2.8):

| Capability | Result |
|---|---|
| GPU compute units | 12 |
| Vulkan device | AMD Radeon 780M Graphics (RADV PHOENIX), Vulkan 1.4.318 |
| `maxMemoryAllocationSize` | 4.0 GiB |
| Heap 1 — dedicated VRAM (device-local) | 26.3 GiB total, 26.0 GiB budget |
| Heap 0 — shared with host (host-visible) | 13.1 GiB total, 13.0 GiB budget |
| Largest single allocation | 4.0 GiB on both heaps (driver cap) |
| Copy bandwidth (read+write) | 66.9 GiB/s dedicated, 66.0 GiB/s shared |
| Fill bandwidth (pure write) | 76.5 GiB/s dedicated, 73.8 GiB/s shared |
| Shared-memory penalty (≥ 4 MiB, average vs dedicated) | copy −0.0%, fill −0.1% (expected on an APU: both heaps are system RAM) |
| CPU write to mapped host memory | ~41–58 GiB/s (varies) |
| CPU read from mapped host memory | ~260 MiB/s |

Notes: bandwidth figures are best-of-5 and vary between runs. This is an APU, so both heaps are system RAM; a discrete GPU with its own VRAM will report different numbers. The one clear shared-memory penalty is CPU access: reading mapped host-visible memory is uncached and ~250× slower than GPU copy. BAR0 is 256 MiB while IP discovery reads 16 GiB of UMA frame buffer as VRAM, which is the known iGPU BAR0 limitation described above.

### HIP vs Vulkan (256 MiB, quick run)

Both `memory_test_hip.sh` and `memory_test_vulkan.sh` on the same 780M. HIP is the reference.

| Metric (256 MiB, quick run) | HIP (ROCm) — reference | Vulkan (RADV) | Vulkan vs HIP |
|---|---|---|---|
| Device copy (read+write) | 60.9 GiB/s | 66.9 GiB/s | 1.10× |
| Device read | 49.8 GiB/s | not measurable | n/a |
| Device write | 70.2 GiB/s | not measurable | n/a |
| Device fill (pure write) | 69.5 GiB/s | 75.4 GiB/s | 1.08× |
| Shared host copy | 49.8 GiB/s | 64.5 GiB/s | 1.30× |
| Shared host read | 38.5 GiB/s | not measurable | n/a |
| Shared host write | 67.0 GiB/s | not measurable | n/a |
| CPU read, mapped memory | 6.0 GiB/s | 0.26 GiB/s | 0.04× |
| CPU write, mapped memory | 55.9 GiB/s | 41.5 GiB/s | 0.74× |
| Largest single allocation | 8.0 GiB (probe cap) | 4.0 GiB (driver cap) | n/a (cap-limited) |
| Compute units | 6 (rocminfo: 12) | not exposed | n/a |
| Theoretical peak | 83.4 GiB/s | not reported | n/a |

`Vulkan vs HIP` = Vulkan throughput ÷ HIP throughput (> 1 means Vulkan faster). Why Vulkan is sometimes faster: the two APIs use different engines and memory types.
- Vulkan's copy/fill use the GPU transfer/blit engine, while the HIP probe runs compute kernels; a blit is not limited by shader occupancy.
- The HIP read kernel is latency/occupancy bound on a small iGPU (read ~50 GiB/s vs write ~70 GiB/s), so it trails a DMA copy on the same memory.
- The "shared" heaps are not identical: Vulkan host-visible memory and HIP pinned `hipHostMalloc` memory have different mappings/caching - Vulkan leads shared copy, HIP leads CPU read (pinned memory is CPU-cacheable, Vulkan's mapping is uncached).
- RADV caps a single allocation at 4 GiB (`maxMemoryAllocationSize`); HIP has no such cap.
Single quick run; figures are best-of-N but still noisy.

## iGPU limitations and remediation

On AMD APU/iGPU systems (e.g. Radeon 780M / gfx1103) the GPU is integrated into the CPU package:

- **Fixed, small BAR0 aperture.** The iGPU reports its UMA frame buffer as VRAM (16 GiB on this machine), but BAR0 is a fixed 256 MiB window. AMD's IP discovery therefore prints `Bar size smaller than needed for binary header`, `All AMD devices failed IP discovery` or `No AMD GPU detected for auto-detection`, even when the BIOS has Above 4G Decoding and Resizable BAR enabled. AMD's release notes state the installation can still complete.
  - Remediation: if `rocminfo` already lists the GPU, continue with `FALLBACK_GENERIC_ROCM=yes`, or call `amdgpu-install --gfxversion=<target>` directly (only works when the repo publishes an `amdrocm-<target>` meta-package), or disable the iGPU in BIOS when a discrete GPU is present. Enabling Above 4G Decoding / Resizable BAR will **not** enlarge the iGPU's BAR.
- **Resizable BAR does not apply to integrated GPUs**, so that BIOS setting has no effect on the iGPU.
- **UMA frame buffer sizing.** The BIOS/UMA carveout is what IP discovery reads as VRAM. Reducing it in BIOS lowers the reported VRAM, but BAR0 stays fixed; it may make the numbers match while also reducing GPU memory available to the driver.
- **Shared memory (GTT) is not slower for GPU work on an APU** - both heaps are the same system RAM, and the measured copy/fill difference is within noise. The real penalty is CPU access: reading mapped host-visible memory is uncached and slow (~260 MiB/s measured, ~250× slower than GPU copy), so stage through a cached copy instead.
- **gfx target support varies by ROCm version.** If a framework does not recognize gfx1103, `HSA_OVERRIDE_GFX_VERSION=11.0.0` is the common 780M workaround; newer ROCm releases ship the gfx1103 target directly.
- **Permissions:** the user must be in the `render` (and `video`) group, and `/dev/kfd` plus `/dev/dri/renderD*` must be accessible.
- **ROCm support for APUs is version/kernel sensitive** - verify against AMD documentation for your release.

## Caveats

- These are helper scripts, not an official AMD installer flow beyond what they automate. Review before running on production systems.
