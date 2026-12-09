# ROCm HW test scripts (this directory)

Install ROCm tooling and run bandwidth/health checks on Ubuntu. Tested on Ubuntu 24.04 "noble" with an AMD iGPU/APU (Radeon 780M / Phoenix3 / RDNA3 class).

All scripts are AI-generated and provided "as is" - review them before running with `sudo`.

## Quick start

```bash
sudo bash ./install_rocm.sh     # install ROCm (+ bandwidth tools)
sudo reboot
bash ./check_rocm_install.sh     # verify the ROCm install
bash ./check_vulkan.sh          # verify Vulkan
```

## Scripts

### Install

- `install_rocm.sh` - Combined installer: installs ROCm via AMD `amdgpu-install` (latest noble `.deb`), then tries to install ROCm bandwidth/validation tools via APT and optionally builds `rocBandwidthTest` from source. Adds the user to the `video`/`render` groups, prints verification steps, and recommends a reboot.
- `install_bandwidth_package.sh` - Best-effort install of ROCm bandwidth/validation packages via APT (`rocbandwidthtest`, `rocm-bandwidth-test`, `rocm-validation-suite`, `rvs`, ...) if they exist in the configured repos. Detects existing `rocBandwidthTest` installs and offers to purge them (`PURGE_EXISTING_BW=yes|no`).

### Check

- `check_rocm_install.sh` - Read-only ROCm health check: paths, packages, version, binaries, optional bandwidth tools (`rocBandwidthTest`/BabelStream), kernel driver, `/dev/kfd` and render nodes, user groups, `rocminfo`/`rocm-smi`, and AMD GPU BAR sizing. Prints `[OK]`/`[WARN]`/`[FAIL]`, lists failures with remediation, and exits `0` (OK), `1` (warnings) or `2` (failures). Run with `sudo` to evaluate VRAM vs BAR0. `PCI_SYSFS_DIR` and `ASSUME_APU_IGPU=yes|no` override the sysfs tree and APU detection.
- `check_vulkan.sh` - Read-only Vulkan capability check: AMD GPU and DRM render nodes, loader and driver packages, ICD manifests and their driver libraries, environment overrides, `vulkaninfo --summary` device report, plus compute units (via `rocminfo`/`clinfo`), memory clock, Vulkan memory heaps (dedicated VRAM vs shared host memory) with budgets and the largest single allocation, and datatype features/extensions (fp16/bf16/fp8/int8/int64, 16-bit storage, cooperative matrix). Runs `memory_test_vulkan.sh --quick` when it is next to it, so the check finishes in a couple of seconds. Same `[OK]`/`[WARN]`/`[FAIL]` output and `0`/`1`/`2` exit codes.

### Test

- `memory_test_vulkan.sh` - Advanced Vulkan memory tests: probes the largest real allocation on the dedicated (device-local) and shared host (host-visible) heaps, then sweeps buffer sizes (64 B, 4 KiB, 64 KiB, 256 KiB, 512 KiB, 1 MiB, 4 MiB, 16 MiB, 32 MiB, 64 MiB, 128 MiB, 256 MiB) measuring copy (read+write), the read and write streams of the copy, and fill (pure write), plus CPU read/write through mapped host memory. Dedicated memory at each size is the reference and shared-heap results show signed degradation. `--quick` runs a single 256 MiB size. Env: `VK_ALLOC_TEST_MAX_MB`, `VK_BW_MAX_MB`, `VK_BW_ITERS`, `VK_SIZES`. Requires `cc` and `libvulkan-dev`.
- `memory_test_hip.sh` - HIP counterpart of `memory_test_vulkan.sh`: prints gfx target, integrated/discrete type, compute units, clocks and theoretical peak bandwidth, probes the largest `hipMalloc` (dedicated VRAM) and mapped `hipHostMalloc` (shared host memory) allocation, then sweeps the same sizes measuring copy (read+write), read, write and fill kernels on both heaps plus CPU mapped read/write. Shared-heap averages are reported as degradation from the dedicated heap. `--quick` runs a single 256 MiB size. Env: `HIP_ALLOC_TEST_MAX_MB`, `HIP_BW_MAX_MB`, `HIP_BW_ITERS`, `HIP_SIZES`, `HIPCC`, `HIPCC_FLAGS`. Requires `hipcc` and the HIP headers.
- `test-rocm-bandwidth.sh` - Quick test sweep with a summary table: system info, ROCm/GPU detection, CPU-CPU memory copy benchmark, and notes on CPU-GPU/GPU-GPU (needs `rocBandwidthTest` for accurate numbers). Reports dedicated VRAM (best effort via `rocm-smi`) and total system memory.

## Usage

### 1) Install ROCm + bandwidth tools

```bash
sudo bash ./install_rocm.sh
sudo reboot
```

After reboot:

```bash
rocminfo
rocm-smi
```

### 2) Verify the ROCm install

```bash
bash ./check_rocm_install.sh
```

### 3) Check Vulkan capability

```bash
bash ./check_vulkan.sh
```

Installs nothing; for the full device report install `vulkan-tools` (`sudo apt install vulkan-tools`).

### 4) Advanced Vulkan memory tests

Runs the full allocation probe and bandwidth size sweep (needs `cc` and `libvulkan-dev`):

```bash
bash ./memory_test_vulkan.sh
bash ./memory_test_vulkan.sh --quick   # fast single-size run
```

### 5) Advanced HIP memory tests

HIP counterpart of the Vulkan probe (needs `hipcc` and the HIP headers):

```bash
bash ./memory_test_hip.sh
bash ./memory_test_hip.sh --quick     # fast single-size run
```

### 6) Install bandwidth/validation tools (optional)

Requires ROCm repos configured.

```bash
sudo bash ./install_bandwidth_package.sh
```

### 7) Run the bandwidth test helper

```bash
bash ./test-rocm-bandwidth.sh
```

## Installer behavior (`install_rocm.sh`)

- **Existing installs:** detects ROCm via `/opt/rocm` and installed `rocm*`/`amdrocm*` packages and asks whether to purge it first (removes packages plus leftover `/opt/rocm*` trees). Control with `PURGE_EXISTING_ROCM=yes` or `PURGE_EXISTING_ROCM=no`.
- **Result reporting:** prints whether the install succeeded or failed (unexpected aborts included). After success it runs `check_rocm_install.sh` with `/opt/rocm/bin` on PATH: warnings keep exit code 0, verification failures exit with code 2.
- **Logging:** all output (apt/amdgpu-install included) goes to `./install_rocm.log` in the current directory, falling back to `${TMPDIR:-/tmp}`. The installer runs under `script(1)` so TTY-aware tools keep live progress; without `script` it falls back to `tee` + `stdbuf`. Override with `ROCM_INSTALL_LOG=/path/to/file`, or `ROCM_INSTALL_LOG=none` to disable logging. The log is mode `0644` and, under `sudo`, owned by the invoking user.
- **Early hardware report:** prints CPU (model, vendor, logical CPUs), memory, kernel/architecture, virtualization, then AMD GPU(s) with BAR0 size, Above-4G placement, resizable-BAR capability, iGPU/dGPU label and known iGPU issues.
- **BAR/IP-discovery checks:** re-runs AMD's `amd-ip-discovery` logic (read-only) after the `lspci` listing and whenever warnings appear. Prints BDF, device ID, BAR0 size, VRAM (from BAR5), required BAR0 size (`VRAM - 64 KiB + 12`) and the verdict (with signature/checksum validation when BAR0 is large enough).
- **Stop gate:** on failure it asks `Stop the installer now? [Y/n]` (default stop; non-interactive runs stop). `FALLBACK_GENERIC_ROCM=yes` continues anyway. On APU/iGPU the prompt flips to `Continue with the installer? [Y/n]` (default yes) and non-interactive runs continue, unless `FALLBACK_GENERIC_ROCM=no`.
- **Adaptive BIOS advice:** reads BAR0's address and `resource0_resize`. If BAR0 is above 4G with no resizable-BAR support it stops recommending those BIOS options and suggests a BIOS/kernel update, a smaller UMA frame buffer, or `FALLBACK_GENERIC_ROCM=yes`.
- **APU/iGPU known limitation:** a `Bar size smaller than needed for binary header` result is a **known limitation**, not a failure (diagnostics print `WARN`). Override detection with `ASSUME_APU_IGPU=yes|no`. See [iGPU limitations](#igpu-limitations-and-remediation).
- **gfx override:** on APUs it offers `amdgpu-install --gfxversion=gfx1103` (default yes) when `amdrocm-gfx1103` exists in the repos; otherwise it warns and uses generic packages. Control with `GFX_OVERRIDE=yes|no` and `GFX_OVERRIDE_TARGET=<target>`; a failed targeted install falls back to generic.
- **Repo repair:** if the AMDGPU/ROCm apt lists or keyring were removed (e.g. by an earlier purge), it restores them from the `amdgpu-install` package before continuing.

## Measured results (Radeon 780M / Phoenix3)

Measured with `check_vulkan.sh` (capabilities) and `memory_test_vulkan.sh` (bandwidth) on an AMD Ryzen 7 260 APU (16 CPU threads, 46.8 GiB RAM, Ubuntu 24.04.5, Mesa 25.2.8):

| Capability | Result |
|---|---|
| GPU compute units | 12 |
| Vulkan device | AMD Radeon 780M Graphics (RADV PHOENIX), Vulkan 1.4.318 |
| `maxMemoryAllocationSize` | 4.0 GiB |
| Heap 1 - dedicated VRAM (device-local) | 26.3 GiB total, 26.0 GiB budget |
| Heap 0 - shared with host (host-visible) | 13.1 GiB total, 13.0 GiB budget |
| Largest single allocation | 4.0 GiB on both heaps (driver cap) |
| Copy bandwidth (read+write) | 66.9 GiB/s dedicated, 66.0 GiB/s shared |
| Fill bandwidth (pure write) | 76.5 GiB/s dedicated, 73.8 GiB/s shared |
| Shared-memory penalty (>= 4 MiB, avg vs dedicated) | copy -0.0%, fill -0.1% (expected on an APU: both heaps are system RAM) |
| CPU write to mapped host memory | ~41-58 GiB/s (varies) |
| CPU read from mapped host memory | ~260 MiB/s |

Bandwidth figures are best-of-5 and vary between runs. This is an APU, so both heaps are system RAM; a discrete GPU with its own VRAM will report different numbers. The one clear shared-memory penalty is CPU access: reading mapped host-visible memory is uncached and ~250x slower than GPU copy. BAR0 is 256 MiB while IP discovery reads 16 GiB of UMA frame buffer as VRAM (the known iGPU BAR0 limitation below).

### HIP vs Vulkan (256 MiB, quick run)

Both `memory_test_hip.sh` and `memory_test_vulkan.sh` on the same 780M. HIP is the reference.

| Metric (256 MiB, quick run) | HIP (ROCm) - reference | Vulkan (RADV) | Vulkan vs HIP |
|---|---|---|---|
| Device copy (read+write) | 60.9 GiB/s | 66.9 GiB/s | 1.10x |
| Device read | 49.8 GiB/s | not measurable | n/a |
| Device write | 70.2 GiB/s | not measurable | n/a |
| Device fill (pure write) | 69.5 GiB/s | 75.4 GiB/s | 1.08x |
| Shared host copy | 49.8 GiB/s | 64.5 GiB/s | 1.30x |
| Shared host read | 38.5 GiB/s | not measurable | n/a |
| Shared host write | 67.0 GiB/s | not measurable | n/a |
| CPU read, mapped memory | 6.0 GiB/s | 0.26 GiB/s | 0.04x |
| CPU write, mapped memory | 55.9 GiB/s | 41.5 GiB/s | 0.74x |
| Largest single allocation | 8.0 GiB (probe cap) | 4.0 GiB (driver cap) | n/a (cap-limited) |
| Compute units | 6 (rocminfo: 12) | not exposed | n/a |
| Theoretical peak | 83.4 GiB/s | not reported | n/a |

`Vulkan vs HIP` = Vulkan throughput / HIP throughput (> 1 means Vulkan faster). Why Vulkan is sometimes faster: the two APIs use different engines and memory types.

- Vulkan's copy/fill use the GPU transfer/blit engine, while the HIP probe runs compute kernels; a blit is not limited by shader occupancy.
- The HIP read kernel is latency/occupancy bound on a small iGPU (read ~50 GiB/s vs write ~70 GiB/s), so it trails a DMA copy on the same memory.
- The "shared" heaps are not identical: Vulkan host-visible memory and HIP pinned `hipHostMalloc` memory have different mappings/caching - Vulkan leads shared copy, HIP leads CPU read (pinned memory is CPU-cacheable, Vulkan's mapping is uncached).
- RADV caps a single allocation at 4 GiB (`maxMemoryAllocationSize`); HIP has no such cap.

Single quick run; figures are best-of-N but still noisy.

## iGPU limitations and remediation

On AMD APU/iGPU systems (e.g. Radeon 780M / gfx1103) the GPU is integrated into the CPU package. On an APU, shared memory (GTT) is not slower than dedicated memory for GPU work - both are the same system RAM; the real penalty is CPU access.

| Limitation | What happens | Remediation |
|---|---|---|
| Fixed, small BAR0 aperture | IP discovery reports the UMA frame buffer as VRAM (16 GiB here) but BAR0 is a fixed 256 MiB window, so it prints `Bar size smaller than needed for binary header`, `All AMD devices failed IP discovery` or `No AMD GPU detected for auto-detection` even with Above 4G Decoding / Resizable BAR enabled. AMD's release notes say the install can still complete. | If `rocminfo` lists the GPU, continue with `FALLBACK_GENERIC_ROCM=yes`; or `amdgpu-install --gfxversion=<target>` when the repo publishes `amdrocm-<target>`; or disable the iGPU in BIOS when a dGPU is present. Above 4G / ReBAR will **not** enlarge the iGPU BAR. |
| Resizable BAR does not apply | The BIOS ReBAR setting has no effect on the iGPU. | None needed; ignore it for the iGPU. |
| UMA frame buffer sizing | The BIOS carveout is what IP discovery reads as VRAM. Shrinking it lowers the reported VRAM but BAR0 stays fixed and the GPU loses memory. | Leave it at a sane size; don't shrink it just to silence the message. |
| Slow CPU access to mapped GPU memory | Reading mapped host-visible memory is uncached (~260 MiB/s measured, ~250x slower than GPU copy). | Stage through a cached copy instead of reading mapped memory from the CPU. |
| gfx target support varies | Frameworks may not recognize gfx1103. | `HSA_OVERRIDE_GFX_VERSION=11.0.0` is the common 780M workaround; newer ROCm releases ship gfx1103 directly. |
| Permissions | `/dev/kfd` and `/dev/dri/renderD*` need `render` (and `video`) group access. | `sudo usermod -aG video,render "$USER"`, then re-login. |
| ROCm support is version/kernel sensitive | APU support changes between ROCm releases and kernels. | Verify against AMD documentation for your release. |

## Caveats

- These are helper scripts, not an official AMD installer flow beyond what they automate. Review before running on production systems.
