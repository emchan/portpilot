# Hardware test scripts (hwtest)

Scripts to install and test GPU compute stacks on Ubuntu, plus a comparison
tool that runs the vendor-appropriate testers and records the results.

Tested on:

- **Ubuntu 24.04 "noble"** with an AMD iGPU/APU (Radeon 780M / Phoenix3 / RDNA3 class).
- **WSL2 (Ubuntu 22.04)** with an NVIDIA RTX 3060 (CUDA, and Vulkan through Mesa Dozen).
- **WSL2** with an NVIDIA GTX 1080 Max-Q (CUDA; no Vulkan ICD installed).

All scripts are AI-generated and provided "as is" - review them before running with `sudo`.

## Contents

- [Layout](#layout)
- [Quick start](#quick-start)
  - [AMD iGPU](#amd-igpu)
  - [WSL2 + NVIDIA](#wsl2--nvidia)
- [Comparing results with `test_compare.py`](#comparing-results-with-test_comparepy)
- [Native Linux vs WSL2](#native-linux-vs-wsl2)
- [Measured results](#measured-results)
  - [Radeon 780M (Ubuntu 24.04)](#radeon-780m-ubuntu-2404)
  - [RTX 3060 (WSL2)](#rtx-3060-wsl2)
  - [GTX 1080 Max-Q (WSL2)](#gtx-1080-max-q-wsl2)
  - [Cross-GPU comparison](#cross-gpu-comparison)
- [AMD iGPU limitations and remediation](#amd-igpu-limitations-and-remediation)
- [Caveats](#caveats)

## Layout

| Path | Contents |
|---|---|
| `rocm/` | ROCm/HIP: installer, health check, HIP memory tests, bandwidth helper (see `rocm/README.md`) |
| `vulkan/` | Vulkan: capability check, memory tests and a WSL2 Dozen (dzn) setup helper (see `vulkan/README.md`) |
| `cuda/` | NVIDIA CUDA: installer, health check, memory tests, VRAM oversubscription probe and GEMM compute sweep (see `cuda/README.md`) |
| `pingpongtest/` | Host<->device migration ping-pong for CUDA, HIP, Vulkan and SYCL (see `pingpongtest/README.md`) |
| `msccl/` | MSCCL collective test (see `CCL.md`) |
| `CCL.md` | Collective-communication tests for NCCL, RCCL and MSCCL in Podman, with CPU and single-GPU modes |
| `test_compare.py` | Detects the GPU vendor, runs the matching memory/ping-pong/compute testers and records results in `memory-results.csv` / `pingpong-results.csv` / `compute-results.csv` |

## Quick start

### AMD iGPU

```bash
cd rocm
sudo bash ./install_rocm.sh
sudo reboot
bash ./check_rocm_install.sh
cd ../vulkan && bash ./check_vulkan.sh
```

### WSL2 + NVIDIA

```bash
cd vulkan && bash ./setup_dozen.sh        # user-local Vulkan driver, no sudo
cd ../cuda && bash ./check_cuda_install.sh
cd .. && python3 ./test_compare.py --mode bandwidth --quick
```

## Comparing results with `test_compare.py`

`test_compare.py` detects the GPU vendor first (`nvidia-smi`, `rocminfo`, sysfs and `lspci`) and runs only the matching API:

- CUDA on NVIDIA
- HIP/ROCm on AMD
- Vulkan when a hardware Vulkan ICD is present, including a user-local Mesa Dozen install from `vulkan/setup_dozen.sh` on WSL2
- Intel GPUs (i915/xe) through Vulkan, and SYCL when a SYCL compiler is installed

It parses the testers' tables and appends CSV rows tagged with the machine and GPU: hostname, environment (`linux`/`wsl`), kernel, CPU and RAM, GPU name, gfx/sm target, compute units, dedicated/shared GPU memory, and a label. That makes BIOS/UMA sweeps or different machines comparable.

With no options it runs everything in quick mode:

```bash
python3 ./test_compare.py                                  # all tests, quick
python3 ./test_compare.py --quick --label uma=8G
python3 ./test_compare.py --mode bandwidth --quick          # Vulkan/CUDA/HIP memory tests
python3 ./test_compare.py --mode pingpong  --quick          # host<->device migration bounce
python3 ./test_compare.py --mode compute   --quick          # vector vs matrix GEMM sweep
```

Options:

- `--mode all|bandwidth|pingpong|compute` (default `all`)
- `--quick` (default) / `--full`
- `--vendor auto|amd|intel|nvidia`
- `--label`, `--memory-csv PATH`, `--pingpong-csv PATH`, `--compute-csv PATH`
- `--iters N`, `--timeout SEC`
- `--skip-vulkan`, `--skip-hip` (bandwidth/pingpong)
- `--skip-rocm` (compute)
- `--skip-cuda` (bandwidth/pingpong/compute)
- `--skip-sycl` (pingpong)

Without `--label`, bandwidth mode uses the memory configuration as the label. Results accumulate in `memory-results.csv` / `pingpong-results.csv` / `compute-results.csv`; an existing file with a different schema is backed up first.

## Native Linux vs WSL2

The scripts run under native Linux and WSL2 (Ubuntu on Windows). The comparison script records which one it detected per row, because GPU memory figures and driver behavior differ:

- **Native Linux:** `/sys/class/drm`, `/dev/kfd` and `/dev/dri` are provided by the real kernel driver.
- **WSL2:** the GPU is passed through `/dev/dxg` (with `/dev/dri` via `d3d12` Mesa); some sysfs/ROCm details may be missing or differ. NVIDIA Vulkan needs Mesa's Dozen driver, which Ubuntu does not ship - `vulkan/setup_dozen.sh` installs it without root (see `vulkan/README.md`).

Detection is `WSL_DISTRO_NAME` or `microsoft` in the kernel release. Override the stored value by editing the CSV only if you know the detection is wrong.

## Measured results

Figures below are from quick runs unless noted, and vary run to run. Raw rows live in `memory-results.csv`, `pingpong-results.csv` and `compute-results.csv`.

### Radeon 780M (Ubuntu 24.04)

#### Memory: Vulkan vs HIP (256 MiB)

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

#### Compute: vector vs matrix (rocBLAS)

`rocm/test_vector_vs_matrix.sh` sweeps GEMM shapes (`N` for NxNxN, or `MxNxK`) and compares the vector fp32 VALU path with the matrix fp16/bf16/int8 WMMA path via rocBLAS. RDNA3 has no MFMA/systolic array (that is CDNA), so WMMA is the closest matrix path. Example run on the 780M (TFLOPS; int8 is TOPS):

| N | fp32 | fp16 | bf16 | int8 | fp16/fp32 | int8/fp32 |
|---|---|---|---|---|---|---|
| 256 | 0.19 | 0.32 | 0.26 | 0.64 | +67% | +239% |
| 512 | 0.25 | 0.60 | 0.43 | 2.22 | +139% | +790% |
| 1024 | 0.33 | 1.07 | 0.90 | 5.95 | +221% | +1678% |
| 2048 | 0.84 | 1.84 | 1.34 | 11.69 | +118% | +1284% |
| 4096 | 0.75 | 1.66 | 1.26 | 10.53 | +121% | +1303% |

Thin, fat and very large shapes behave similarly, e.g. `4096x128x4096`: fp16 +225%, int8 +1204% over fp32; `8192x8192x8192`: fp16 +121%, int8 +1223%. Small shapes are launch/occupancy bound; large ones approach memory-bandwidth limits. Figures vary run to run.

`cuda/test_vector_vs_matrix.sh` is the CUDA counterpart: it uses cuBLAS on the same shapes and compares the fp32 FMA path with the fp16/bf16/int8 tensor-core path.

### RTX 3060 (WSL2)

#### Memory: CUDA vs Vulkan (256 MiB)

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

#### Dedicated VRAM vs shared memory

`cuda/memory_oversubscribe_test.sh` measures what happens when allocations exceed the 12 GiB of dedicated VRAM. It keeps `cudaMalloc` chunks alive past the dedicated limit and writes each with `cudaMemset`, then re-writes them to detect paging. It deliberately overcommits GPU memory, so run it on an idle machine (default cap 20 GiB; `--max-mb`, `--chunk-mb`, `--iters`).

Result with 1 GiB chunks:

| Range | Write bandwidth | Backing memory |
|---|---:|---|
| Chunks 1-11 (up to 11 GiB) | ~318 GiB/s | dedicated VRAM |
| Chunk 12 (11-12 GiB) | ~38 GiB/s | transition |
| Chunks 13-20 (12-20 GiB) | ~11.5 GiB/s | Windows shared GPU memory |

`cudaMalloc` reached **20 GiB on a 12 GiB card** - 8 GiB above the dedicated total - and `cudaMemGetInfo` reported 0 bytes free past that point. A second write pass gave the same per-chunk numbers, so the early chunks were not being paged out; the excess allocations were backed by shared memory from the start. Writes to that pool run at roughly 1/27th of dedicated-memory speed.

The full dedicated/shared sweep at 256 MiB shows the same split without oversubscription:

| Metric | Dedicated VRAM | Shared host RAM | Change |
|---|---:|---:|---:|
| CUDA copy | 290.7 GiB/s | 15.1 GiB/s | -94% |
| CUDA read | 290.8 GiB/s | 10.0 GiB/s | -95% |
| CUDA write | 282.6 GiB/s | 11.9 GiB/s | -95% |

This is the Windows/WDDM shared GPU memory pool, not Linux HMM/UVM: WSL2 does not load the Linux `nvidia` module (no `/dev/nvidia*`, no `/sys/module/nvidia`), and the probe uses plain `cudaMalloc`, not `cudaMallocManaged`. Native Linux UVM/HMM oversubscription would behave differently and is not covered here.

#### Compute: vector vs matrix (cuBLAS)

CUDA counterpart on the RTX 3060 (WSL2, CUDA 11.5, quick run; TFLOPS, int8 TOPS):

| N | fp32 | fp16 | bf16 | int8 | fp16/fp32 | int8/fp32 |
|---|---|---|---|---|---|---|
| 256 | 0.31 | 0.30 | 0.29 | 0.52 | -4% | +69% |
| 1024 | 5.86 | 12.53 | 12.24 | 12.06 | +114% | +106% |

The 256 shape is launch-bound and shows no tensor-core gain; at 1024 the fp16/bf16/int8 paths roughly double fp32 throughput.

Use `python3 ./test_compare.py --mode compute` to record these in `compute-results.csv`; it picks rocBLAS on AMD and cuBLAS on NVIDIA automatically.

### GTX 1080 Max-Q (WSL2)

ASUS ROG laptop: Intel Core i7-8750H, 13.7 GiB RAM, NVIDIA GTX 1080 Max-Q (Pascal, sm_61, 20 SMs, 8 GiB GDDR5X), WSL2. No Vulkan ICD is installed, so only the CUDA testers ran.

#### Memory: CUDA (256 MiB)

| Metric | CUDA |
|---|---:|
| Device copy (read+write) | 203.4 GiB/s |
| Device read | 193.2 GiB/s |
| Device write | 193.7 GiB/s |
| Device fill (pure write) | 193.6 GiB/s |
| Shared host copy | 9.3 GiB/s |
| Shared host read | 9.6 GiB/s |
| Shared host write | 7.4 GiB/s |
| CPU read, mapped memory | 6.8 GiB/s |
| CPU write, mapped memory | 10.6 GiB/s |
| Dedicated GPU memory | 8.0 GiB |

The four device metrics land within ~5% of each other (193-203 GiB/s), so the probe is bandwidth-bound rather than engine-bound on this card. Staging through host-visible memory costs ~20x (9.3 vs 203 GiB/s), the same WDDM shared-memory penalty seen on the RTX 3060 under WSL2.

#### Ping-pong: managed memory (256 MiB)

| Mechanism | h2d | d2h |
|---|---:|---:|
| managed | 4.63 GiB/s (54.1 ms) | 2.02 GiB/s (123.6 ms) |

Fault-driven managed migration is slow and asymmetric here: d2h is ~2.3x slower than h2d.

#### Compute: vector vs matrix (cuBLAS)

| N | fp32 | fp16 | bf16 | int8 | fp16/fp32 | int8/fp32 |
|---|---|---|---|---|---|---|
| 256 | 0.18 | 0.17 | 0.22 | 0.22 | -5% | +24% |
| 1024 | 3.86 | 4.22 | 2.6 | 7.8 | +9% | +102% |

Pascal has no tensor cores, so fp16/bf16 gain little over fp32; the int8 gain at 1024 comes from the reduced-precision path, not matrix units.

### RTX 3060 + UHD 630 (native Linux)

Both GPUs live in one machine (RTX 3060 discrete + Intel UHD Graphics 630 integrated), so the same CPU and RAM are behind every row. Percentages are the fraction of the fastest result in each row.

| Test | Metric | RTX 3060 (CUDA) | RTX 3060 (Vulkan) | UHD 630 (Vulkan) |
|---|---|---|---|---|
| Bandwidth, 256 MiB | device copy | 308.7 GiB/s (100%) | 278.7 (90%) | 16.9 (5%) |
| | device fill | 317.2 (100%) | 245.6 (77%) | 8.5 (3%) |
| | shared/host copy | 16.8 (99%) | 16.5 (98%) | 16.9 (100%) |
| | CPU read, mapped | 12.1 (98%) | - | 12.4 (100%) |
| | CPU write, mapped | 27.6 (100%) | - | 27.7 (100%) |
| Compute, 1024 GEMM | fp32 | 7.76 TFLOPS | - | - |
| | fp16 / bf16 / int8 | 18.82 / 18.88 / 18.62 | - | - |
| Ping-pong | h2d best | prefetch 10.20 (99%), managed 5.6-6.8 | 10.28 (100%) | 8.40 (82%) |
| | d2h best | prefetch 4.75 (45%), managed 3.27 (31%) | 10.53 (100%) | 8.35 (79%) |
| Capacity | GPU memory | 12 GiB dedicated + 23.4 shared | | 23.4 GiB shared |

- For VRAM-resident work the RTX 3060 is ~18x the iGPU (309 vs 17 GiB/s); the iGPU has no dedicated memory, its "device" heap is DDR4.
- Shared/host memory is identical across both GPUs (~16-17 GiB/s GPU copy, ~12/28 GiB/s CPU read/write): same RAM, same PCIe.
- Tensor cores give the RTX 3060 ~2.4x over fp32 at 1024 (fp16/bf16/int8 ~18.8 vs 7.8). The GEMM sweep has no Vulkan path, so the iGPU has no compute row.
- Migration: Vulkan copies are the ceiling; UVM prefetch matches h2d but caps at ~45% for d2h, and fault-driven managed memory is slowest. The iGPU is ~80% of the RTX's best both ways and symmetric, with no PCIe hop.
- Copy throughput is flat from 64 MiB to 1 GiB on both GPUs. Ping-pong rows are medians of 3 full sweeps; details and per-size tables are in `pingpongtest/README.md`.

#### PCIe BAR sizing (this host)

Read from `/sys/bus/pci/devices/*/resource`:

| Device | BAR | Size | Address space |
|---|---|---|---|
| RTX 3060 (`01:00.0`) | BAR0 (MMIO) | 16 MiB | below 4G |
| | BAR1 (VRAM aperture) | 256 MiB | above 4G |
| | BAR3 | 32 MiB | above 4G |
| UHD 630 (`00:02.0`) | BAR0 (MMIO) | 16 MiB | above 4G |
| | BAR2 (aperture) | 256 MiB | above 4G |

Above-4G decoding is enabled. The RTX 3060 exposes Resizable BAR (`resource1_resize` bitmap `0x7fc0`: supported sizes 64 MiB to 16 GiB), but BAR1 is at the 256 MiB default - a full-VRAM aperture requires enabling Resizable BAR in the BIOS and rebooting. On a single-GPU Linux compute host the practical benefit is small; large BARs mainly help games, GPU peer-to-peer, GPUDirect RDMA/storage and GPU passthrough. The UHD 630 exposes no resizable-BAR capability, and its aperture is system RAM anyway.

### Cross-GPU comparison

Quick runs at 256 MiB, CUDA on NVIDIA and HIP on AMD. Percentages are the fraction of the fastest result in each row. The Radeon 780M is an APU with shared DDR5; the two NVIDIA GPUs are discrete. The 780M row ran native Linux, both NVIDIA rows under WSL2, so environments are not controlled.

| Metric | Radeon 780M (HIP) | GTX 1080 Max-Q (CUDA) | RTX 3060 (CUDA) |
|---|---:|---:|---:|
| Device copy | 62.8 GiB/s (22%) | 203.4 (71%) | 286.4 (100%) |
| Device fill | 71.8 (25%) | 193.6 (67%) | 288.9 (100%) |
| Shared/host copy | 50.5 (100%) | 9.3 (18%) | 13.2 (26%) |
| CPU read, mapped | 6.9 (93%) | 6.8 (92%) | 7.4 (100%) |
| CPU write, mapped | 57.8 (100%) | 10.6 (18%) | 17.3 (30%) |
| Ping-pong managed h2d | 30.5 (100%) | 4.63 (15%) | 6.8 (22%) |
| Ping-pong managed d2h | 27.3 (100%) | 2.02 (7%) | 3.27 (12%) |
| Compute 1024³ fp32 | 0.33 (6%) | 3.86 (66%) | 5.86 (100%) |
| Compute 1024³ fp16 | 1.07 (9%) | 4.22 (34%) | 12.53 (100%) |
| Compute 1024³ int8 | 5.95 (49%) | 7.8 (65%) | 12.06 (100%) |

- Discrete-GPU device bandwidth orders RTX 3060 > GTX 1080 Max-Q > 780M. The APU only leads where system RAM is the medium - shared copy, CPU-mapped writes and ping-pong - because it has no PCIe hop.
- Tensor cores explain most of the compute spread: the RTX 3060's fp16 is ~3x the GTX 1080 Max-Q's, while fp32 is only ~1.5x faster.
- Managed-memory migration is the WSL2 weak spot for both NVIDIA GPUs; the 780M moves data at 27-30 GiB/s in both directions.

## AMD iGPU limitations and remediation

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
- The CCL tests ([`CCL.md`](CCL.md)) run inside Podman. When the NVIDIA Container Toolkit/CDI is not installed, `ccl_common.sh` passes `/dev/nvidia*` and the host driver libraries directly into the container; NCCL was verified this way on an RTX 3060 (single rank, ~143-155 GiB/s all-reduce above 1 MiB). RCCL needs an AMD GPU and MSCCL needs a build or `MSCCL_HOME`.
- The VRAM oversubscription probe measures the Windows shared GPU memory pool (WDDM) on WSL2, not Linux HMM/UVM; it uses plain `cudaMalloc`, and native Linux oversubscription behavior is not covered.
- On WSL2, Vulkan through Mesa Dozen (`vulkan/setup_dozen.sh`) is non-conformant ("testing use only"); compare its rows with CUDA/HIP as indicative rather than as driver quality. Details in `vulkan/README.md`.
