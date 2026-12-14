# CUDA HW test scripts

Install NVIDIA CUDA and run memory bandwidth/compute/health checks on Ubuntu. General information and environment notes live in [`../README.md`](../README.md).

These scripts have been exercised on WSL2 with an NVIDIA RTX 3060 (CUDA 11.5 toolkit from the distro packages); review them before running on other setups.

All scripts are AI-generated and provided "as is".

## Scripts

### Install

- `install_cuda.sh` - Installs the CUDA toolkit on Ubuntu: adds NVIDIA's CUDA apt repository (`cuda-keyring`), optionally installs the NVIDIA driver (`cuda-drivers`) when `nvidia-smi` is missing, installs `cuda-toolkit` (or a pinned version), adds the user to the `video` group, writes `./install_cuda.log`, prints the result, and runs the check script.
  - Env: `CUDA_PACKAGE` (default `cuda-toolkit`), `CUDA_VERSION` (e.g. `12-6`), `INSTALL_DRIVER=yes|no`, `PURGE_EXISTING_CUDA=yes|no`, `CUDA_INSTALL_LOG` (default `./install_cuda.log`, `none` disables).

### Check

- `check_cuda_install.sh` - Read-only CUDA health check: paths (`/usr/local/cuda`, `nvcc`), packages, version, kernel module and `/dev/nvidia*` nodes, permissions/groups, `nvidia-smi` (GPU, driver, CUDA version, BAR1), and NVIDIA GPU BAR sizing (Above 4G / Resizable BAR on BAR1). Prints `[OK]`/`[WARN]`/`[FAIL]`, lists failures with remediation, and exits `0`/`1`/`2`.

### Test

- `memory_test_cuda.sh` - Memory tests (CUDA counterpart of `../rocm/memory_test_hip.sh`): device info (compute capability, SMs, clocks, theoretical peak), largest `cudaMalloc` (dedicated VRAM) and mapped `cudaHostAlloc` (shared host memory) allocation, then a buffer-size sweep (64 B .. 256 MiB) measuring copy (read+write), read, write and fill kernels on both heaps plus CPU mapped read/write. Shared-heap averages are reported as degradation from the dedicated heap.
  - `--quick` runs a single 256 MiB size.
  - Env: `CUDA_ALLOC_TEST_MAX_MB`, `CUDA_BW_MAX_MB`, `CUDA_BW_ITERS`, `CUDA_SIZES`, `NVCC`, `NVCC_FLAGS`.
- `test_vector_vs_matrix.sh` - Compute sweep (CUDA counterpart of `../rocm/test_vector_vs_matrix.sh`): runs cuBLAS `cublasGemmEx` for each GEMM shape in fp32 (vector/FMA), fp16, bf16 and int8 (tensor cores) and prints TFLOPS/TOPS plus the matrix-path speedup.
  - `--quick` uses the shapes `256 1024` and fewer iterations.
  - Env: `GEMM_SIZES` (each `N` or `MxNxK`), `GEMM_ITERS`, `NVCC`, `NVCC_FLAGS`.
- `test_nccl.sh` - NCCL collective test run inside a Podman container (see [`../CCL.md`](../CCL.md)): builds the shared `../ccl_collectives.c` harness against NCCL, runs the CPU/OpenMP reference all-reduce and the single-GPU collective set (all-reduce, broadcast, all-gather, reduce-scatter, all-to-all, send/recv), and supports `--trace` (strace, NCCL debug logs, stack dumps) and `--profile` (Nsight Systems by default, Nsight Compute with `--profile ncu`). GPU passthrough uses NVIDIA CDI, the NVIDIA Container Toolkit, or a manual device + driver bind-mount fallback; if no GPU is visible the GPU run is skipped and the CPU run still works.
- `memory_oversubscribe_test.sh` - Probe whether `cudaMalloc` can exceed dedicated VRAM by spilling into the Windows shared GPU memory pool on WSL2. Allocates chunks (kept alive), writes each with `cudaMemset`, reports per-chunk bandwidth and `cudaMemGetInfo`, then re-writes every chunk to detect paging. Deliberately overcommits GPU memory; default cap 20 GiB.
  - Options: `--max-mb N`, `--chunk-mb N`, `--iters N`.
  - Env: `OVS_MAX_MB`, `OVS_CHUNK_MB`, `OVS_ITERS`, `NVCC`, `NVCC_FLAGS`.

## Usage

### 1) Install CUDA

```bash
sudo bash ./install_cuda.sh
sudo reboot
```

### 2) Verify the install

```bash
bash ./check_cuda_install.sh
nvidia-smi
nvcc --version
```

### 3) Memory and compute tests

```bash
bash ./memory_test_cuda.sh
bash ./memory_test_cuda.sh --quick         # fast single-size run
bash ./test_vector_vs_matrix.sh
bash ./test_vector_vs_matrix.sh --quick    # fast GEMM sweep
bash ./memory_oversubscribe_test.sh        # VRAM vs shared-memory spillover
```

Use `python3 ../test_compare.py` to run the vendor-appropriate testers and append both sets of results to the CSVs.

## Notes

- The KFD-style device nodes do not exist here; NVIDIA uses `/dev/nvidiactl`, `/dev/nvidia0`, `/dev/nvidia-uvm` (and `/dev/nvidia-modeset`), normally owned by `root:video`.
- Resizable BAR applies to BAR1 (the VRAM aperture) on NVIDIA GPUs; the check reports BAR0 (registers) and BAR1 sizes plus `resource1_resize` if the GPU/BIOS exposes resizing.
- Under WSL2 the NVIDIA driver is provided by Windows (`nvidia-smi` from `/usr/lib/wsl/lib`); the Linux `nvidia` module and `/dev/nvidia*` nodes are absent, and the GPU is passed through `/dev/dxg`. `check_cuda_install.sh` detects this instead of reporting a missing driver.
- Under WSL2, cuBLAS depends on the unversioned `libcuda.so`, which otherwise resolves to the native Linux driver in `/lib/x86_64-linux-gnu` (which cannot see the GPU). `test_vector_vs_matrix.sh` puts `/usr/lib/wsl/lib` first at run time so cuBLAS reaches the WSL driver stub.
- `memory_oversubscribe_test.sh` exercises the CUDA API via the WSL stack (`/dev/dxg` -> Windows WDDM), not Linux HMM/UVM: WSL2 does not load the Linux `nvidia` module, so shared-memory spillover is managed by the Windows display driver. It uses plain `cudaMalloc`, not `cudaMallocManaged`, so no unified-memory/HMM path is involved.
