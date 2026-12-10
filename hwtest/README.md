# Hardware test scripts (hwtest)

Scripts to install and test GPU compute stacks on Ubuntu. Tested on Ubuntu 24.04 "noble" with an AMD iGPU/APU (Radeon 780M / Phoenix3 / RDNA3 class) and on WSL2 (Ubuntu 22.04) with an NVIDIA RTX 3060 (CUDA and Vulkan through Mesa Dozen).

All scripts are AI-generated and provided "as is" - review them before running with `sudo`.

## Layout

| Path | Contents |
|---|---|
| `rocm/` | ROCm/HIP: installer, health check, HIP memory tests, bandwidth helper (see `rocm/README.md`) |
| `vulkan/` | Vulkan: capability check, memory tests and a WSL2 Dozen (dzn) setup helper (see `vulkan/README.md`) |
| `cuda/` | NVIDIA CUDA: installer, health check, memory tests and GEMM compute sweep (see `cuda/README.md`) |
| `test_compare.py` | Detects the GPU vendor, runs the matching memory/compute testers and records results in `memory-results.csv` / `compute-results.csv` |

## Quick start (AMD iGPU)

```bash
cd rocm
sudo bash ./install_rocm.sh
sudo reboot
bash ./check_rocm_install.sh
cd ../vulkan && bash ./check_vulkan.sh
```

## Quick start (WSL2 + NVIDIA)

```bash
cd vulkan && bash ./setup_dozen.sh        # user-local Vulkan driver, no sudo
cd ../cuda && bash ./check_cuda_install.sh
cd .. && python3 ./test_compare.py --mode bandwidth --quick
```

## Comparing results over many configurations

`test_compare.py` detects the GPU vendor first (`nvidia-smi`, `rocminfo`, sysfs and `lspci`) and only runs the matching API: CUDA on NVIDIA, HIP/ROCm on AMD, plus Vulkan when a hardware Vulkan ICD is present (including a user-local Mesa Dozen install from `vulkan/setup_dozen.sh` on WSL2). It parses the testers' tables and appends CSV rows tagged with the graphics chip (name, gfx/sm target, compute units), dedicated/shared GPU memory, CPU model and RAM, environment (`linux` or `wsl`), kernel, hostname and a label - so BIOS/UMA sweeps or different machines can be compared. With no options it runs everything in quick mode:

```bash
python3 ./test_compare.py                                  # all tests, quick
python3 ./test_compare.py --quick --label uma=8G
python3 ./test_compare.py --mode bandwidth --quick          # Vulkan/CUDA/HIP memory tests
python3 ./test_compare.py --mode compute   --quick          # vector vs matrix GEMM sweep
```

Options: `--mode all|bandwidth|compute` (default `all`), `--quick` (default) / `--full`, `--vendor auto|amd|nvidia`, `--label`, `--memory-csv PATH`, `--compute-csv PATH`, `--iters N`, `--timeout SEC`, plus `--skip-vulkan`/`--skip-hip` (bandwidth) and `--skip-rocm`/`--skip-cuda` (compute; `--skip-cuda` also skips the CUDA bandwidth tester). Without `--label` the bandwidth mode uses the memory configuration as the label. Results accumulate in `memory-results.csv` / `compute-results.csv`; an existing file with a different schema is backed up first.

## Environment: Linux vs WSL

The scripts run under native Linux and WSL2 (Ubuntu on Windows). The comparison script records which one it detected (`linux` or `wsl`) per row, since GPU memory figures and driver behavior differ:

- Native Linux: `/sys/class/drm`, `/dev/kfd`, `/dev/dri` are provided by the real kernel driver.
- WSL2: the GPU is passed through `/dev/dxg` (with `/dev/dri` via `d3d12` Mesa); some sysfs/ROCm details may be missing or differ. NVIDIA Vulkan needs Mesa's Dozen driver, which Ubuntu does not ship - `vulkan/setup_dozen.sh` installs it without root (see `vulkan/README.md`).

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

## Cross-API comparison (RTX 3060, WSL2, 256 MiB, quick run)

NVIDIA Vulkan on WSL2 runs through Mesa Dozen (`vulkan/setup_dozen.sh`), which translates Vulkan to Direct3D 12. CUDA uses the native WSL driver stub. Values are from one `test_compare.py --mode bandwidth --quick` run.

| Metric | CUDA | Vulkan (Dozen) | Vulkan vs CUDA |
|---|---|---|---|
| Device copy (read+write) | 286.4 GiB/s | 243.0 GiB/s | 0.85x |
| Device fill (pure write) | 288.9 GiB/s | 9.4 GiB/s | 0.03x |
| Shared/host-visible copy | 13.2 GiB/s | 13.6 GiB/s | 1.03x |
| Dedicated GPU memory | 12.0 GiB | 11.8 GiB heap | n/a |
| Shared host memory | system RAM | 15.9 GiB heap | n/a |

CUDA and Vulkan agree closely on copy bandwidth (Vulkan within ~15%), and both are similarly slow when staging through host-visible memory. The fill gap is a Dozen shader-path limitation, not the GPU's write bandwidth: CUDA's fill kernel reaches ~289 GiB/s while Dozen's fill is ~9 GiB/s. Only copy and fill overlap between the two testers; CUDA also reports separate read and write streams.

Dozen is explicitly non-conformant ("testing use only"), so treat the Vulkan row as indicative. See `vulkan/README.md` for setup and caveats.

## Compute: vector vs matrix (Radeon 780M)

`rocm/test_vector_vs_matrix.sh` sweeps GEMM shapes (`N` for NxNxN, or `MxNxK`) and compares the vector fp32 VALU path with the matrix fp16/bf16/int8 WMMA path via rocBLAS. `cuda/test_vector_vs_matrix.sh` is the CUDA counterpart: it uses cuBLAS on the same shapes and compares fp32 FMA with the fp16/bf16/int8 tensor-core path. RDNA3 has no MFMA/systolic array (that is CDNA), so WMMA is the closest matrix path. Example run on the 780M (TFLOPS; int8 is TOPS):

| N | fp32 | fp16 | bf16 | int8 | fp16/fp32 | int8/fp32 |
|---|---|---|---|---|---|---|
| 256 | 0.19 | 0.32 | 0.26 | 0.64 | +67% | +239% |
| 512 | 0.25 | 0.60 | 0.43 | 2.22 | +139% | +790% |
| 1024 | 0.33 | 1.07 | 0.90 | 5.95 | +221% | +1678% |
| 2048 | 0.84 | 1.84 | 1.34 | 11.69 | +118% | +1284% |
| 4096 | 0.75 | 1.66 | 1.26 | 10.53 | +121% | +1303% |

Thin, fat and very large shapes behave similarly, e.g. `4096x128x4096`: fp16 +225%, int8 +1204% over fp32; `8192x8192x8192`: fp16 +121%, int8 +1223%. Small shapes are launch/occupancy bound, large ones approach memory-bandwidth limits; figures vary run to run. Use `python3 ./test_compare.py --mode compute` to record them in `compute-results.csv` across configurations; it picks rocBLAS on AMD and cuBLAS on NVIDIA automatically.

CUDA counterpart on the RTX 3060 (WSL2, CUDA 11.5, quick run; TFLOPS, int8 TOPS):

| N | fp32 | fp16 | bf16 | int8 | fp16/fp32 | int8/fp32 |
|---|---|---|---|---|---|---|
| 256 | 0.31 | 0.30 | 0.29 | 0.52 | -4% | +69% |
| 1024 | 5.86 | 12.53 | 12.24 | 12.06 | +114% | +106% |

The 256 shape is launch-bound and shows no tensor-core gain; at 1024 the fp16/bf16/int8 paths roughly double fp32 throughput.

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
- The CUDA scripts have been exercised under WSL2 on an NVIDIA RTX 3060 (distro CUDA 11.5 toolkit); the WSL-specific driver handling is covered in `cuda/README.md`.
- On WSL2, Vulkan through Mesa Dozen (`vulkan/setup_dozen.sh`) is non-conformant ("testing use only"); compare its rows with CUDA/HIP as indicative rather than as driver quality. Details in `vulkan/README.md`.
