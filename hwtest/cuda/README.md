# CUDA HW test scripts

Install NVIDIA CUDA and run memory bandwidth/health checks on Ubuntu. General information and environment notes live in [`../README.md`](../README.md).

These scripts have only been syntax-checked in this repo's environment (no NVIDIA GPU or `nvcc` available). Review them before running.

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

### 3) Memory tests

```bash
bash ./memory_test_cuda.sh
bash ./memory_test_cuda.sh --quick   # fast single-size run
```

## Notes

- The KFD-style device nodes do not exist here; NVIDIA uses `/dev/nvidiactl`, `/dev/nvidia0`, `/dev/nvidia-uvm` (and `/dev/nvidia-modeset`), normally owned by `root:video`.
- Resizable BAR applies to BAR1 (the VRAM aperture) on NVIDIA GPUs; the check reports BAR0 (registers) and BAR1 sizes plus `resource1_resize` if the GPU/BIOS exposes resizing.
- Under WSL2 the NVIDIA driver is provided by Windows (`nvidia-smi.exe` / the WSL driver); the usual Linux device nodes may be absent.
