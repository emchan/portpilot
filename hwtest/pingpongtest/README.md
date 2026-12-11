# pingpongtest - host <-> device migration ping-pong

Bounces a buffer between the GPU and the CPU and records the effective
bandwidth in each direction.  It complements the one-way bandwidth tests in
`../cuda/`, `../rocm/` and `../vulkan/` by measuring the *migration* path
(page faults / copy engines / staging copies) that matters for unified and
oversubscribed memory.

Rows are printed in a machine-readable form and collected by
`../test_compare.py --mode pingpong` into `pingpong-results.csv`:

```
pingpong <mechanism> <size_bytes> <h2d_gib_s> <d2h_gib_s> <h2d_ms> <d2h_ms>
```

`h2d` is the host-to-device phase (migration to the GPU) and `d2h` the
device-to-host phase (migration back to the CPU).

## Testers

| script | API | mechanism | hardware |
|---|---|---|---|
| `pingpong_cuda.sh` | CUDA | `cudaMallocManaged` + UVM faults, and `cudaMemPrefetchAsync` | NVIDIA |
| `pingpong_hip.sh` | HIP | `hipMallocManaged` faults, and `hipMemPrefetchAsync` | AMD (ROCm) |
| `pingpong_vulkan.sh` | Vulkan | device-local <-> host-visible buffer copies | NVIDIA, AMD, Intel |
| `pingpong_sycl.sh` | SYCL USM | `malloc_device`/`malloc_host` + `queue::memcpy` | any SYCL backend |

Vulkan has no managed memory, so its ping-pong is the copy pair
(device-local -> host-visible -> device-local) rather than a page migration.
On integrated GPUs both sides are the same system RAM, so the numbers reflect
memory copies rather than PCIe transfers.

## Usage

```bash
bash ./pingpong_cuda.sh --quick
bash ./pingpong_vulkan.sh --quick
# through the dispatcher (records CSV):
python3 ../test_compare.py --mode pingpong --quick --vendor nvidia
```

Every tester accepts `--quick` (one 256 MiB size) and the environment
variables `PP_SIZES_MB` (space-separated MiB sizes) and `PP_ITERS`
(iterations).  Compiler overrides: `NVCC`/`NVCC_FLAGS`, `HIPCC`/`HIP_FLAGS`,
`CC`, `SYCL_COMPILER`/`SYCL_FLAGS`.

To target a specific Vulkan GPU use `PP_VK_DEVICE` (physical device index)
and/or `VK_ICD_FILENAMES`, e.g. the integrated Intel GPU:

```bash
VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/intel_icd.json bash ./pingpong_vulkan.sh --quick
```

## Measured results

Quick runs (256 MiB) on a host with an RTX 3060 (discrete) and an Intel UHD
Graphics 630 (integrated), native Linux. Fractions are relative to the
fastest h2d / d2h row in the table.

| GPU | API | mechanism | h2d GiB/s | h2d frac | d2h GiB/s | d2h frac |
|---|---|---|---|---|---|---|
| RTX 3060 | Vulkan | copy | 10.24 | 100% | 10.48 | 100% |
| RTX 3060 | CUDA | prefetch | 10.09 | 99% | 4.55 | 43% |
| RTX 3060 | CUDA | managed (faults) | 6.68 | 65% | 3.23 | 31% |
| UHD 630 | Vulkan | copy | 8.38 | 82% | 7.93 | 76% |

The CUDA rows include page-fault/migration overhead for managed memory
(prefetch uses the copy engines, faults do not); the Vulkan rows are plain
buffer copies. The iGPU has no PCIe hop, so its copies run in system RAM.
Numbers vary run to run.
