# Vulkan HW test scripts

Check Vulkan capability and measure memory bandwidth on AMD (or any Vulkan) GPUs. General information, environment notes and the cross-API comparison live in [`../README.md`](../README.md).

All scripts are AI-generated and provided "as is" - review them before running.

## Scripts

- `setup_dozen.sh` - Enable Vulkan on WSL2 by installing Mesa's Dozen (`dzn`) driver, which translates Vulkan to Direct3D 12 and reaches the GPU through `/dev/dxg`. Ubuntu does not build `dzn`, so the script extracts the `mesa-vulkan-drivers` package from the `ppa:kisak/turtle` PPA under `~/.local/share/mesa-dzn` (no root, no system change) and writes an ICD manifest plus an `env.sh`. `--system` installs the PPA system-wide with `sudo` instead. `--check` reports status, `--print-env` prints exports, `--run`/`--quick` run `memory_test_vulkan.sh`, and `--remove` deletes the user-local install.
- `check_vulkan.sh` - Read-only capability check: AMD GPU and DRM render nodes, loader and driver packages, ICD manifests and their driver libraries, environment overrides, `vulkaninfo --summary` device report, compute units (via `rocminfo`/`clinfo`), memory clock, memory heaps (dedicated VRAM vs shared host memory) with budgets and the largest single allocation, and datatype features/extensions (fp16/bf16/fp8/int8/int64, 16-bit storage, cooperative matrix). Runs `memory_test_vulkan.sh --quick` when it is next to it, so the check finishes in a couple of seconds.
- `memory_test_vulkan.sh` - Advanced memory tests: probes the largest real allocation on the dedicated (device-local) and shared host (host-visible) heaps, then sweeps buffer sizes (64 B, 4 KiB, 64 KiB, 256 KiB, 512 KiB, 1 MiB, 4 MiB, 16 MiB, 32 MiB, 64 MiB, 128 MiB, 256 MiB) measuring copy (read+write), the read and write streams of the copy, and fill (pure write), plus CPU read/write through mapped host memory. Dedicated memory at each size is the reference and shared-heap results show signed degradation.

The check and memory scripts print `[OK]`/`[WARN]`/`[FAIL]`, summarize failures with remediation, and exit `0` (OK), `1` (warnings) or `2` (failures).

## Requirements

- `libvulkan1` and `mesa-vulkan-drivers` (or another Vulkan driver)
- `vulkan-tools` for the full device report (`sudo apt install vulkan-tools`)
- `cc` and `libvulkan-dev` for the memory tests (`sudo apt install build-essential libvulkan-dev`)
- On WSL2: the user-local Dozen install from `setup_dozen.sh`, or a system-wide Dozen build

## Usage

```bash
bash ./check_vulkan.sh
bash ./memory_test_vulkan.sh
bash ./memory_test_vulkan.sh --quick   # fast single-size run
```

Env for the memory tests: `VK_ALLOC_TEST_MAX_MB`, `VK_BW_MAX_MB`, `VK_BW_ITERS`, `VK_SIZES`. The check and memory scripts install nothing.

## WSL2 and Mesa Dozen

WSL2 exposes the GPU through `/dev/dxg`, not the native NVIDIA/AMD kernel drivers, so the vendor Vulkan ICDs (`nvidia_icd.json`, `radeon_icd.json`) cannot drive it, and Ubuntu does not build Mesa's `dzn` (Dozen, Vulkan-over-Direct3D-12) driver. Without `dzn` the only visible device is the `llvmpipe` CPU rasterizer.

`setup_dozen.sh` installs `dzn` without root by extracting the `mesa-vulkan-drivers` package from the `kisak/turtle` PPA for the host's Ubuntu release:

```bash
bash ./setup_dozen.sh                     # extract under ~/.local/share/mesa-dzn
bash ./setup_dozen.sh --check             # is dzn installed and does it see the GPU?
bash ./setup_dozen.sh --run --quick       # memory tests through Dozen
source ~/.local/share/mesa-dzn/env.sh     # use it in other programs
eval "$(bash ./setup_dozen.sh --print-env)"   # same exports, without a file
bash ./setup_dozen.sh --remove            # undo the user-local install
```

`--system` runs `add-apt-repository ppa:kisak/turtle` and installs the PPA system-wide instead (needs `sudo` and upgrades Mesa for the whole system).

`env.sh` sets `VK_DRIVER_FILES`/`VK_ICD_FILENAMES` to the local manifest, selects the NVIDIA or AMD D3D12 adapter, and puts `/usr/lib/wsl/lib` on `LD_LIBRARY_PATH` so `dzn` can load `libd3d12.so`/`libdxcore.so`. `test_compare.py` also finds a Dozen install in the default prefix (or any manifest named in `VK_DRIVER_FILES`/`VK_ICD_FILENAMES`) and applies the same environment to the Vulkan tester, so `python3 ../test_compare.py --mode bandwidth --quick` includes a Vulkan row once `setup_dozen.sh` has run. A custom `--prefix` needs `source .../env.sh` (or the exported variables) for `test_compare.py` to see it.

Dozen is explicitly non-conformant (the loader prints "testing use only"). Treat its numbers as indicative, compare them with the CUDA/HIP row rather than as a driver-quality reference, and note that some `vulkaninfo` fields and extensions differ from a native driver.

### Measured on WSL2 (RTX 3060, Mesa 25.0.7 Dozen)

| Capability | Result |
|---|---|
| Vulkan device | Microsoft Direct3D12 (NVIDIA GeForce RTX 3060), Vulkan 1.2.305 |
| Dedicated VRAM heap | 11.8 GiB |
| Shared host heap | 15.9 GiB |
| `maxMemoryAllocationSize` | 2.0 GiB |
| Copy bandwidth (256 MiB, quick) | ~250-260 GiB/s dedicated, ~14 GiB/s shared |
| Fill bandwidth (256 MiB, quick) | ~9-10 GiB/s dedicated |

The fill figure is far below CUDA's (~295 GiB/s) on the same GPU; Dozen's shader path is not representative of peak write bandwidth. Copy speed is close to the CUDA number, so the Vulkan row is still useful for cross-API comparison.

## Measured capabilities (Radeon 780M, Ubuntu 24.04)

Measured with `check_vulkan.sh` on an AMD Ryzen 7 260 APU (16 CPU threads, 46.8 GiB RAM, Mesa 25.2.8):

| Capability | Result |
|---|---|
| GPU compute units | 12 (via rocminfo) |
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

Bandwidth figures are best-of-5 and vary between runs. On an APU both heaps are system RAM; a discrete GPU with its own VRAM will report different numbers. The one clear shared-memory penalty is CPU access: reading mapped host-visible memory is uncached and ~250x slower than GPU copy.

BAR0 on this machine is 256 MiB while IP discovery reads 16 GiB of UMA frame buffer as VRAM - the known iGPU BAR0 limitation described in [`../README.md`](../README.md#igpu-limitations-and-remediation).
