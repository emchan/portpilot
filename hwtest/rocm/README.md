# ROCm / HIP HW test scripts

Install ROCm and run HIP bandwidth/health checks on Ubuntu. Tested on Ubuntu 24.04 "noble" with an AMD iGPU/APU (Radeon 780M / Phoenix3 / RDNA3 class). General information, environment notes and the cross-API comparison live in [`../README.md`](../README.md).

All scripts are AI-generated and provided "as is" - review them before running with `sudo`.

## Scripts

### Install

- `install_rocm.sh` - Combined installer: installs ROCm via AMD `amdgpu-install` (latest noble `.deb`), then tries to install ROCm bandwidth/validation tools via APT and optionally builds `rocBandwidthTest` from source. Adds the user to the `video`/`render` groups, prints verification steps, and recommends a reboot.
- `install_bandwidth_package.sh` - Best-effort install of ROCm bandwidth/validation packages via APT (`rocbandwidthtest`, `rocm-bandwidth-test`, `rocm-validation-suite`, `rvs`, ...) if they exist in the configured repos. Detects existing `rocBandwidthTest` installs and offers to purge them (`PURGE_EXISTING_BW=yes|no`).

### Check

- `check_rocm_install.sh` - Read-only ROCm health check: paths, packages, version, binaries, optional bandwidth tools (`rocBandwidthTest`/BabelStream), kernel driver, `/dev/kfd` and render nodes, user groups, `rocminfo`/`rocm-smi`, and AMD GPU BAR sizing. Prints `[OK]`/`[WARN]`/`[FAIL]`, lists failures with remediation, and exits `0` (OK), `1` (warnings) or `2` (failures). Run with `sudo` to evaluate VRAM vs BAR0. `PCI_SYSFS_DIR` and `ASSUME_APU_IGPU=yes|no` override the sysfs tree and APU detection.

### Test

- `memory_test_hip.sh` - Advanced HIP memory tests: prints gfx target, integrated/discrete type, compute units, clocks and theoretical peak bandwidth, probes the largest `hipMalloc` (dedicated VRAM) and mapped `hipHostMalloc` (shared host memory) allocation, then sweeps buffer sizes (64 B .. 256 MiB) measuring copy (read+write), read, write and fill kernels on both heaps plus CPU mapped read/write. Shared-heap averages are reported as degradation from the dedicated heap. `--quick` runs a single 256 MiB size. Env: `HIP_ALLOC_TEST_MAX_MB`, `HIP_BW_MAX_MB`, `HIP_BW_ITERS`, `HIP_SIZES`, `HIPCC`, `HIPCC_FLAGS`. Requires `hipcc` and the HIP headers.
- `test-rocm-bandwidth.sh` - Quick test sweep with a summary table: system info, ROCm/GPU detection, CPU-CPU memory copy benchmark, and notes on CPU-GPU/GPU-GPU (needs `rocBandwidthTest` for accurate numbers). Reports dedicated VRAM (best effort via `rocm-smi`) and total system memory.
- `test_vector_vs_matrix.sh` - Sweeps GEMM shapes and compares the vector (fp32 VALU) and matrix (fp16/bf16/int8 WMMA) compute paths with rocBLAS: prints a tab-justified TFLOPS/TOPS table per shape (fp16/bf16/int8 speedup over fp32) and takeaways. Shapes can be `N` (NxNxN) or `MxNxK`, so thin, fat and very large matrices are covered. On RDNA3 there is no MFMA/systolic array (that is CDNA), so WMMA is the closest matrix path. `--quick` uses smaller shapes. Env: `GEMM_SIZES` (default squares 128..8192 plus thin/fat shapes), `GEMM_ITERS`, `HIPCC`, `HIPCC_FLAGS`. Requires `hipcc`, HIP headers and rocBLAS headers. A full sweep of the default shapes takes a while (the 8192 GEMM dominates).
- `test_rccl.sh` - RCCL collective test run inside a Podman container (see [`../CCL.md`](../CCL.md)): builds the shared `../ccl_collectives.c` harness against RCCL, runs the CPU/OpenMP reference all-reduce and the single-GPU collective set (all-reduce, broadcast, all-gather, reduce-scatter, all-to-all, send/recv), and supports `--trace` (strace, RCCL debug logs, stack dumps) and `--profile` (Nsight Systems by default, Nsight Compute with `--profile ncu`). GPU passthrough uses `/dev/kfd` + `/dev/dri`; without them the GPU run is skipped and the CPU run still works.
- `profile_mem_events.sh` - Profiles memory events of a program. For each enabled collector it runs the program and records the output plus the `pgmigrate_success`/`pgmigrate_fail` deltas from `/proc/vmstat`: baseline run, `perf stat -e cycles,instructions,cache-misses`, `perf record -e mm:mm_migrate_pages` (+ report), `trace-cmd record -e migrate -e mm_migrate_pages` (+ report) and `AMDuProfCLI collect --event power` when installed. It also snapshots the AMDGPU/KFD debugfs counters (`dri/*/amdgpu_vm_info`, `dri/0/amdgpu_vram_mm`, `amdgpu_gtt_mm`, `kfd/proc/*/stats`, recursive `migrate` matches) before/after. Usage: `sudo bash ./profile_mem_events.sh -- <program> [args...]`; `--out DIR` chooses the results directory and `--skip-*` flags disable individual collectors.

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

### 3) Advanced HIP memory tests

```bash
bash ./memory_test_hip.sh
bash ./memory_test_hip.sh --quick   # fast single-size run
```

For the interactive HIP vs Vulkan sweep across configurations, see `../test_compare.py --mode bandwidth`.

### 4) Vector vs matrix compute test

Compares fp32 (vector) with fp16/bf16 (WMMA matrix) rocBLAS GEMM throughput:

```bash
bash ./test_vector_vs_matrix.sh
bash ./test_vector_vs_matrix.sh --quick   # smaller GEMM
```

### 5) Install bandwidth/validation tools (optional)

Requires ROCm repos configured.

```bash
sudo bash ./install_bandwidth_package.sh
```

### 6) Run the bandwidth test helper

```bash
bash ./test-rocm-bandwidth.sh
```

## Installer behavior (`install_rocm.sh`)

- **Existing installs:** detects ROCm via `/opt/rocm` and installed `rocm*`/`amdrocm*` packages and asks whether to purge it first (removes packages plus leftover `/opt/rocm*` trees). Control with `PURGE_EXISTING_ROCM=yes` or `PURGE_EXISTING_ROCM=no`.
- **Result reporting:** prints whether the install succeeded or failed (unexpected aborts included). After success it runs `check_rocm_install.sh` with `/opt/rocm/bin` on PATH: warnings keep exit code 0, verification failures exit with code 2.
- **Logging:** all output (apt/amdgpu-install included) goes to `./install_rocm.log`, falling back to `${TMPDIR:-/tmp}`. The installer runs under `script(1)` so TTY-aware tools keep live progress; without `script` it falls back to `tee` + `stdbuf`. Override with `ROCM_INSTALL_LOG=/path/to/file`, or `ROCM_INSTALL_LOG=none` to disable logging. The log is mode `0644` and, under `sudo`, owned by the invoking user.
- **Early hardware report:** prints CPU, memory, kernel/architecture, virtualization, then AMD GPU(s) with BAR0 size, Above-4G placement, resizable-BAR capability, iGPU/dGPU label and known iGPU issues.
- **BAR/IP-discovery checks:** re-runs AMD's `amd-ip-discovery` logic (read-only) after the `lspci` listing and whenever warnings appear. Prints BDF, device ID, BAR0 size, VRAM (from BAR5), required BAR0 size (`VRAM - 64 KiB + 12`) and the verdict (with signature/checksum validation when BAR0 is large enough).
- **Stop gate:** on failure it asks `Stop the installer now? [Y/n]` (default stop; non-interactive runs stop). `FALLBACK_GENERIC_ROCM=yes` continues anyway. On APU/iGPU the prompt flips to `Continue with the installer? [Y/n]` (default yes) and non-interactive runs continue, unless `FALLBACK_GENERIC_ROCM=no`.
- **Adaptive BIOS advice:** reads BAR0's address and `resource0_resize`. If BAR0 is above 4G with no resizable-BAR support it stops recommending those BIOS options and suggests a BIOS/kernel update, a smaller UMA frame buffer, or `FALLBACK_GENERIC_ROCM=yes`.
- **APU/iGPU known limitation:** a `Bar size smaller than needed for binary header` result is a **known limitation**, not a failure (diagnostics print `WARN`). Override detection with `ASSUME_APU_IGPU=yes|no`. See [iGPU limitations](../README.md#igpu-limitations-and-remediation).
- **gfx override:** on APUs it offers `amdgpu-install --gfxversion=gfx1103` (default yes) when `amdrocm-gfx1103` exists in the repos; otherwise it warns and uses generic packages. Control with `GFX_OVERRIDE=yes|no` and `GFX_OVERRIDE_TARGET=<target>`; a failed targeted install falls back to generic.
- **Repo repair:** if the AMDGPU/ROCm apt lists or keyring were removed (e.g. by an earlier purge), it restores them from the `amdgpu-install` package before continuing.

## ROCm-specific notes

- On APUs, ROCm support varies by ROCm release and kernel; verify against AMD documentation.
- The known Radeon 780M BAR0 limitation and its workarounds (`FALLBACK_GENERIC_ROCM`, `--gfxversion`, `HSA_OVERRIDE_GFX_VERSION=11.0.0`) are summarized in [`../README.md`](../README.md#igpu-limitations-and-remediation).
