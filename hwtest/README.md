# Hardware test scripts (hwtest)

Scripts to install and test GPU compute stacks on Ubuntu. Tested on Ubuntu 24.04 "noble" with an AMD iGPU/APU (Radeon 780M / Phoenix3 / RDNA3 class); the CUDA scripts target NVIDIA hardware but have not been tested on a GPU here.

All scripts are AI-generated and provided "as is" - review them before running with `sudo`.

## Layout

| Path | Contents |
|---|---|
| `rocm/` | ROCm/HIP: installer, health check, HIP memory tests, bandwidth helper (see `rocm/README.md`) |
| `vulkan/` | Vulkan: capability check and memory tests (see `vulkan/README.md`) |
| `cuda/` | NVIDIA CUDA: installer, health check, CUDA memory tests (see `cuda/README.md`) |
| `test_bandwidth_compare.py` | Runs the Vulkan and HIP testers, records results in `memory-results.csv` |
| `test_compute_compare.py` | Runs the compute testers (ROCm/HIP, CUDA when present), records vector vs matrix results in `compute-results.csv` |

## Quick start (AMD iGPU)

```bash
cd rocm
sudo bash ./install_rocm.sh
sudo reboot
bash ./check_rocm_install.sh
cd ../vulkan && bash ./check_vulkan.sh
```

## Comparing Vulkan and HIP over many configurations

`test_bandwidth_compare.py` runs both memory testers, parses their tables and appends one CSV row per API and buffer size, tagged with the graphics chip, dedicated/shared GPU memory, CPU model and RAM, environment (`linux` or `wsl`), kernel, hostname and a label. This makes it easy to sweep BIOS/UMA settings or compare machines:

```bash
python3 ./test_bandwidth_compare.py --quick --label uma=8G
python3 ./test_bandwidth_compare.py --quick --label uma=16G
python3 ./test_bandwidth_compare.py --full  --label uma=16G
```

Options: `--quick` (default) / `--full`, `--label`, `--csv PATH`, `--skip-vulkan`, `--skip-hip`, `--iters N`, `--timeout SEC`. Without `--label` the memory configuration is used as the label. Results accumulate in `memory-results.csv`; an existing file with a different schema is backed up first.

## Comparing compute (vector vs matrix) results

`test_compute_compare.py` runs the compute testers (`rocm/test_vector_vs_matrix.sh`, and `cuda/test_vector_vs_matrix.sh` when it exists), parses their TFLOPS/TOPS table and appends one CSV row per API and GEMM shape to `compute-results.csv`, tagged with GPU name, gfx target, compute units, CPU, RAM, environment, kernel, hostname and label:

```bash
python3 ./test_compute_compare.py --quick --label uma=8G
python3 ./test_compute_compare.py --full  --label uma=16G
```

Options: `--quick` (default) / `--full`, `--label`, `--csv PATH`, `--skip-rocm`, `--skip-cuda`, `--iters N`, `--timeout SEC`. Rows include fp32/fp16/bf16 TFLOPS, int8 TOPS and the matrix-path percentages per shape, so WMMA gains can be tracked across machines and memory configurations.

## Environment: Linux vs WSL

The scripts run under native Linux and WSL2 (Ubuntu on Windows). The comparison script records which one it detected (`linux` or `wsl`) per row, since GPU memory figures and driver behavior differ:

- Native Linux: `/sys/class/drm`, `/dev/kfd`, `/dev/dri` are provided by the real kernel driver.
- WSL2: the GPU is passed through `/dev/dxg` (with `/dev/dri` via `d3d12` Mesa); some sysfs/ROCm details may be missing or differ.

Detection is `WSL_DISTRO_NAME` or `microsoft` in the kernel release; override the stored value by editing the CSV only if you know the detection is wrong.

## Cross-API comparison (Radeon 780M, 256 MiB, quick run)

HIP is the reference; `Vulkan vs HIP` = Vulkan throughput / HIP throughput (> 1 means Vulkan faster).

| Metric | HIP (ROCm) | Vulkan (RADV) | Vulkan vs HIP |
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

Why Vulkan is sometimes faster: the two APIs use different engines and memory types.

- Vulkan's copy/fill use the GPU transfer/blit engine, while the HIP probe runs compute kernels; a blit is not limited by shader occupancy.
- The HIP read kernel is latency/occupancy bound on a small iGPU (read ~50 GiB/s vs write ~70 GiB/s), so it trails a DMA copy on the same memory.
- The "shared" heaps are not identical: Vulkan host-visible memory and HIP pinned `hipHostMalloc` memory have different mappings/caching - Vulkan leads shared copy, HIP leads CPU read (pinned memory is CPU-cacheable, Vulkan's mapping is uncached).
- RADV caps a single allocation at 4 GiB (`maxMemoryAllocationSize`); HIP has no such cap.

Single quick run; figures are best-of-N but still noisy.

## iGPU limitations and remediation

On AMD APU/iGPU systems (e.g. Radeon 780M / gfx1103) the GPU is integrated into the CPU package. Shared memory (GTT) is not slower than dedicated memory for GPU work - both are the same system RAM; the real penalty is CPU access.

| Limitation | What happens | Remediation |
|---|---|---|
| Fixed, small BAR0 aperture | IP discovery reports the UMA frame buffer as VRAM (16 GiB here) but BAR0 is a fixed 256 MiB window, so it prints `Bar size smaller than needed for binary header`, `All AMD devices failed IP discovery` or `No AMD GPU detected for auto-detection` even with Above 4G Decoding / Resizable BAR enabled. AMD's release notes say the install can still complete. | If `rocminfo` lists the GPU, continue with `FALLBACK_GENERIC_ROCM=yes`; or `amdgpu-install --gfxversion=<target>` when the repo publishes `amdrocm-<target>`; or disable the iGPU in BIOS when a dGPU is present. Above 4G / ReBAR will **not** enlarge the iGPU BAR. |
| Resizable BAR does not apply | The BIOS ReBAR setting has no effect on the iGPU. | None needed; ignore it for the iGPU. |
| UMA frame buffer sizing | The BIOS carveout is what IP discovery reads as VRAM. Shrinking it lowers the reported VRAM but BAR0 stays fixed and the GPU loses memory. | Leave it at a sane size; don't shrink it just to silence the message. |
| Slow CPU access to mapped GPU memory | Reading mapped host-visible memory is uncached (~260 MiB/s measured, ~250x slower than GPU copy). | Stage through a cached copy instead of reading mapped memory from the CPU. |
| gfx target support varies | Frameworks may not recognize gfx1103. | `HSA_OVERRIDE_GFX_VERSION=11.0.0` is the common 780M workaround; newer ROCm releases ship gfx1103 directly. |
| Permissions | `/dev/kfd` and `/dev/dri/renderD*` need `render` (and `video`) group access; NVIDIA `/dev/nvidia*` need `video`. | `sudo usermod -aG video,render "$USER"`, then re-login. |
| ROCm/CUDA support is version/kernel sensitive | GPU support changes between releases and kernels. | Verify against the vendor documentation for your release. |

## Caveats

- These are helper scripts, not an official AMD/NVIDIA installer flow beyond what they automate. Review before running on production systems.
- The CUDA scripts have only been syntax-checked here (no NVIDIA GPU or nvcc in this environment).
