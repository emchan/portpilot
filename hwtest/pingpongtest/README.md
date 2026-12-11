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

Full sweeps (64 MiB / 256 MiB / 1 GiB), median of 3 runs with the min-max
range across runs in brackets, on a host with an RTX 3060 (discrete) and an
Intel UHD Graphics 630 (integrated), native Linux. Fractions are relative to
the fastest median h2d / d2h in each table.

### RTX 3060

| API | mechanism | size | h2d GiB/s | h2d frac | d2h GiB/s | d2h frac |
|---|---|---|---|---|---|---|
| Vulkan | copy | 64 MiB | 10.03 [3.2-10.1] | 100% | 11.44 [3.8-11.7] | 100% |
| Vulkan | copy | 256 MiB | 9.91 [3.3-10.0] | 99% | 11.26 [3.8-11.4] | 98% |
| Vulkan | copy | 1 GiB | 9.67 [3.2-9.7] | 96% | 11.33 [3.9-11.4] | 99% |
| CUDA | prefetch | 64 MiB | 9.95 [8.4-10.0] | 99% | 4.62 [4.5-4.7] | 40% |
| CUDA | prefetch | 256 MiB | 9.84 [9.4-10.0] | 98% | 4.42 [4.4-4.6] | 39% |
| CUDA | prefetch | 1 GiB | 9.63 [9.3-9.7] | 96% | 4.39 [4.2-4.4] | 38% |
| CUDA | managed | 64 MiB | 4.91 [2.6-5.2] | 49% | 3.22 [3.1-3.3] | 28% |
| CUDA | managed | 256 MiB | 5.96 [2.9-6.0] | 59% | 3.15 [3.1-3.2] | 28% |
| CUDA | managed | 1 GiB | 5.94 [3.1-6.0] | 59% | 3.13 [3.1-3.1] | 27% |

### UHD 630

| API | mechanism | size | h2d GiB/s | h2d frac | d2h GiB/s | d2h frac |
|---|---|---|---|---|---|---|
| Vulkan | copy | 64 MiB | 8.17 [8.1-8.3] | 97% | 8.30 [8.2-8.3] | 100% |
| Vulkan | copy | 256 MiB | 8.42 [8.4-8.4] | 100% | 7.97 [7.9-8.1] | 96% |
| Vulkan | copy | 1 GiB | 8.33 [8.3-8.4] | 99% | 8.33 [8.2-8.4] | 100% |

### Findings

- **No size dependence.** Throughput is flat from 64 MiB to 1 GiB, so the cost
  is per byte (transfer limited), not per launch or per page-table setup.
- **Prefetch is stable and reaches the copy ceiling on h2d**: ~9.6-10.0 GiB/s,
  matching Vulkan buffer copies. Its d2h stays at ~4.4 GiB/s (~40% of Vulkan),
  which points at UVM's eviction-to-CPU path, not the PCIe link, as the limiter.
- **Fault-driven managed migration is unstable on h2d** (2.6-6.0 GiB/s across
  runs) and consistently slow on d2h (~3.1-3.2 GiB/s, ~28%). The prefetch
  advantage is a constant multiple at every size, not a warm-up amortization.
- **Integrated GPU is flat and symmetric** at ~8.2-8.4 GiB/s in both
  directions with under 3% spread, as expected when both heaps are DDR4.
- One Vulkan run was uniformly ~3x slower (3.2/3.8 GiB/s); standalone reruns
  were stable at ~10.2 GiB/s, so it was a transient clock/link/contention
  state, not a size effect.
- The CUDA rows include page-fault/migration overhead for managed memory
  (prefetch uses the copy engines, faults do not); the Vulkan rows are plain
  buffer copies. Numbers vary run to run, most of all on the fault path.
