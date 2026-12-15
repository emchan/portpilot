# CCL tests (NCCL, RCCL, MSCCL)

Collective-communication tests for NVIDIA **NCCL**, AMD **RCCL** and Microsoft
**MSCCL**, plus a portable CPU reference. Every test runs inside a **Podman
container**, and each library test has two modes: a CPU reference and a
single-GPU collective run.

The CPU mode is the harness's own OpenMP all-reduce; NCCL/RCCL/MSCCL are
GPU-only libraries, so CPU mode validates the test logic and gives a baseline,
while GPU mode exercises the library. When no GPU is visible, GPU mode exits
with code `2` instead of silently "passing" on the CPU.

All scripts are AI-generated and provided "as is" - review them before running.

## Layout

| Path | Contents |
|---|---|
| `ccl_collectives.c` | Shared C harness: NCCL-compatible GPU collectives + CPU/OpenMP reference |
| `ccl_common.sh` | Shared shell helpers: Podman re-exec, GPU passthrough flags, trace plumbing |
| `cuda/test_nccl.sh` | NCCL test in a CUDA Podman image |
| `rocm/test_rccl.sh` | RCCL test in a ROCm Podman image |
| `msccl/test_msccl.sh` | MSCCL test in a CUDA Podman image (MSCCL is its own library, so it gets its own subfolder) |

MSCCL lives in `msccl/` rather than under `cuda/` or `rocm/`: it is a separate
library layered over the NCCL API (the original MSCCL targets NVIDIA, MSCCL++
also supports AMD), not a vendor runtime like NCCL or RCCL.

## Container model

The scripts refuse to run the tests on the host. On first invocation they
re-exec themselves in `podman run` and set `CCL_IN_CONTAINER=1`; the tests then
run inside that container.

| Library | Default image | GPU passthrough |
|---|---|---|
| NCCL | `docker.io/nvidia/cuda:12.8.1-devel-ubuntu24.04` (ships `libnccl2`/`libnccl-dev`) | NVIDIA CDI, the NVIDIA Container Toolkit, or a manual device + driver bind-mount fallback |
| RCCL | `docker.io/rocm/dev-ubuntu-24.04:latest` | `--device /dev/kfd --device /dev/dri --group-add keep-groups` |
| MSCCL | `docker.io/nvidia/cuda:12.8.1-devel-ubuntu24.04` | same as NCCL |

Override the image with `--image IMG` or `CCL_IMAGE`. CPU mode needs no GPU
passthrough and works in any of these images.

For NVIDIA CDI, generate a spec once on the host:

```bash
sudo nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml
```

Without CDI or the NVIDIA Container Toolkit, `ccl_common.sh` falls back to
passing `/dev/nvidia*` and the host driver libraries (`libcuda`,
`libnvidia-ptxjitcompiler`, `libnvidia-ml`) into the container. That bypasses
the toolkit's version checks, so use it when the host driver matches the
image's CUDA userland. GPU mode still exits `2` when no device is visible.
Under WSL2, GPU access from inside Podman depends on the WSL driver plus the
toolkit, so CPU mode is the reliable path there.

## What is tested

`ccl_collectives.c` builds against `nccl.h` and links `-lnccl`, `-lrccl` or
`-lmsccl`; the three APIs are source-compatible.

| Collective | Calls used | CPU reference | Single GPU (world size 1) |
|---|---|---|---|
| all-reduce | `ncclAllReduce` | yes | yes |
| broadcast | `ncclBroadcast` | - | yes |
| all-gather | `ncclAllGather` | - | yes |
| reduce-scatter | `ncclReduceScatter` | - | yes |
| all-to-all | grouped `ncclSend`/`ncclRecv` | - | needs >= 2 ranks |
| send/recv ring | grouped `ncclSend`/`ncclRecv` | - | needs >= 2 ranks |

Every collective checks results against a computed reference and reports the
maximum absolute error. The all-reduce is also timed over a size sweep
(1, 4, 16, 64, 256 MiB by default) and reports algorithm and bus bandwidth:

- **algorithm bandwidth** = payload bytes / time
- **bus bandwidth** = algorithm bandwidth scaled by `2*(n-1)/n` for `n` ranks
  (equal to algorithm bandwidth at `n = 1`)

With one rank the collective is a local round trip: it proves the library
initializes, creates a communicator, accepts the data type, and moves the
buffers correctly, but it cannot exercise inter-GPU transport. Use
`--devices N` on a host with `N` GPUs to run more ranks in one process.

## Quick start

NCCL (NVIDIA):

```bash
cd cuda
bash ./test_nccl.sh                 # CPU reference + single-GPU NCCL
bash ./test_nccl.sh --quick         # one 16 MiB size
bash ./test_nccl.sh --cpu           # CPU reference only
bash ./test_nccl.sh --gpu --trace   # GPU only, with tracing
```

RCCL (AMD):

```bash
cd rocm
bash ./test_rccl.sh
bash ./test_rccl.sh --quick --devices 1
bash ./test_rccl.sh --cpu
bash ./test_rccl.sh --gpu --quick
```

RCCL container notes:

- The `rocm/dev-ubuntu-24.04:latest` image ships `librccl.so` but not the
  `rccl.h` header or versioned dev package (`amdrocm-rccl-dev10.2`) by default.
- `test_rccl.sh` detects `/opt/rocm/include/rccl/rccl.h` and
  `/opt/rocm/lib/librccl.so`; if missing and running as root it installs
  `amdrocm-rccl-dev*` via `apt-get` (the ROCm repos use version-suffixed names,
  not the bare `rccl`/`rccl-dev` used by NCCL).
- GPU passthrough needs `--device /dev/kfd --device /dev/dri` plus
  `--group-add keep-groups` (rootless Podman) so the container sees the host
  `video`/`render` groups.
- iGPU systems (for example an AMD Radeon 780M) expose one GPU device, so
  `--devices N` with `N > 1` reports `requested N device(s), 1 visible, using 1`.
  Single-rank all-reduce/broadcast/allgather/reduce-scatter pass; all-to-all and
  send/recv are skipped (they need >= 2 ranks).

## Measured results

RCCL in `rocm/dev-ubuntu-24.04:latest` on an AMD Radeon 780M (gfx1103) iGPU
inside Podman (16 MiB, quick run; figures vary run to run):

| Collective | Size | Ranks | Alg. bandwidth | Max error | Result |
|---|---:|---:|---:|---:|---|
| all-reduce | 16 MiB | 1 | ~32 GiB/s | 0 | OK |
| broadcast | 16 MiB | 1 | - | 0 | OK |
| all-gather | 16 MiB | 1 | - | 0 | OK |
| reduce-scatter | 16 MiB | 1 | - | 0 | OK |
| alltoall | 16 MiB | 1 | - | - | SKIP (needs >= 2 ranks) |
| send/recv | 16 MiB | 1 | - | - | SKIP (needs >= 2 ranks) |

The default `--devices` for `test_rccl.sh` is 8, overridable with `--devices N`
or `CCL_DEVICES=N`.


MSCCL:

```bash
cd msccl
bash ./test_msccl.sh                       # CPU reference (GPU skipped unless MSCCL is found)
MSCCL_HOME=/path/to/msccl bash ./test_msccl.sh   # use a prebuilt MSCCL tree
bash ./test_msccl.sh --build               # clone and build microsoft/msccl in the container (slow)
```

## Options

Common to `test_nccl.sh`, `test_rccl.sh` and `test_msccl.sh`:

| Option | Meaning |
|---|---|
| `--cpu` | CPU reference only |
| `--gpu` | GPU collectives only; exits `2` when no GPU is available |
| `--quick` | one 16 MiB size, 5 iterations |
| `--devices N` | ranks/devices for the GPU path (default 1) |
| `--image IMG` | Podman image override |
| `--trace` | trace mode (see below) |
| `--profile [nsys\|ncu]` | Nsight profile (default `nsys`; see below) |
| `--build` | MSCCL only: clone and build `microsoft/msccl` |

Environment knobs:

| Variable | Meaning |
|---|---|
| `CCL_IMAGE` | container image |
| `CCL_SIZES_MB` | comma-separated MiB sizes for the sweep |
| `CCL_ITERS` | timed iterations per size |
| `CCL_DEVICES` | devices for the GPU path |
| `CCL_CPU_MAX_MB` | CPU reference payload cap (default 16 MiB) |
| `CCL_LOG_DIR` | where trace/profile artifacts are written (default `./ccl-trace`) |
| `CCL_TRACE_DIR` | alias for `CCL_LOG_DIR` |
| `CCL_PROFILE` | `nsys` or `ncu` (same as `--profile`) |
| `CCL_PROFILE_INSTALL` | `0` disables installing Nsight Systems in the container |
| `CCL_NSYS_TRACE`, `CCL_NSYS_REPORTS` | override the nsys trace set / stats reports |
| `CCL_NCU_SET` | Nsight Compute section set (default `basic`) |
| `NVCC` / `NVCC_FLAGS`, `HIPCC` / `HIPCC_FLAGS` | compiler overrides |
| `MSCCL_HOME`, `MSCCL_BUILD` | MSCCL tree / build switch |

Exit codes: `0` pass, `1` correctness failure, `2` GPU requested but
unavailable, `3` build or setup failure, `64` bad arguments.

## Trace mode

`--trace` (or `CCL_TRACE=1`) records the dynamic call path of a run:

- **syscall trace** - `strace -f -tt -T` around the test. The default filter is
  `%process,%network,openat,ioctl,mmap,munmap`; override it with
  `CCL_STRACE_FILTER` (for example `%process,%network` or `read,write`).
- **library debug log** - `NCCL_DEBUG=INFO` and
  `NCCL_DEBUG_SUBSYS=INIT,COLL,NET,GRAPH` for NCCL/RCCL/MSCCL, written to a
  per-process file. `NCCL_DEBUG_SUBSYS=ALL` is the noisiest useful setting.
- **stack dumps** - the harness prints a `backtrace()` at every phase boundary,
  and installs a `SIGUSR1` handler, so `kill -USR1 <pid>` dumps the stack of a
  stuck collective. Build with `-Wl,--export-dynamic` (the scripts do) for
  symbol names.
- **gdb stack dump** - `CCL_GDB=1` attaches gdb after `CCL_GDB_DELAY` seconds
  (default 2) and writes `thread apply all bt`.
- **linker trace** - `CCL_TRACE_LIBS=1` adds `LD_DEBUG=libs` to show which
  `libnccl`/`librccl`/`libmsccl` objects are resolved.
- **tool install** - `strace`/`gdb` are installed in the ephemeral container on
  demand (`CCL_TRACE_INSTALL=0` disables that).

Artifacts land in `ccl-trace/<lib>-<timestamp>/`:

```
run-<label>.log       console output (library log + stack dumps)
strace-<label>.log    syscall trace
nccl-<label>.<pid>.log library debug log (when the library is exercised)
gdb-<label>.log       stack dump (CCL_GDB=1)
```

`ccl-trace/` is ignored by git. Example:

```bash
bash ./test_nccl.sh --gpu --trace --quick
CCL_GDB=1 CCL_TRACE_LIBS=1 bash ./test_nccl.sh --gpu --trace
```

## Profiling

`--profile` (or `CCL_PROFILE=nsys|ncu`) collects an NVIDIA GPU profile. `--trace`
and `--profile` can be combined, but profiling wins; the strace wrapper is
skipped in that case.

| Mode | Tool | Records |
|---|---|---|
| `nsys` (default) | Nsight Systems | CUDA API calls, GPU memcpys/memsets, kernels, NVTX and OS runtime ranges |
| `ncu` | Nsight Compute | Per-kernel metrics (the `basic` section set by default) |

Artifacts land in the same `<logdir>` as traces:

```
nsys-<label>.nsys-rep    Nsight Systems report (open with nsys-ui)
nsys-<label>.sqlite      exported database (query with sqlite3)
nsys-stats-<label>.txt   cuda_api_sum / cuda_gpu_mem_time_sum / cuda_gpu_kern_sum / nvtx_sum
nsys-<label>.log        profiler console output
ncu-<label>.csv         per-kernel metrics (ncu mode)
ncu-<label>.err         profiler diagnostics (ncu mode)
```

Examples:

```bash
bash ./test_nccl.sh --gpu --quick --profile            # nsys
bash ./test_nccl.sh --gpu --quick --profile ncu        # ncu
CCL_LOG_DIR=./ccl-logs bash ./test_nccl.sh --gpu --profile
```

Notes:

- Nsight Systems is installed in the ephemeral container on demand
  (~340 MB; `CCL_PROFILE_INSTALL=0` disables it). Nsight Compute ships with the
  CUDA toolkit image.
- Profiling adds `--cap-add=SYS_ADMIN --security-opt seccomp=unconfined` to the
  Podman invocation.
- With one rank NCCL performs copies rather than launching compute kernels:
  `ncu` reports `No kernels were profiled` and the nsys kernel summary is empty.
  nsys still records the API and memcpy timeline; use `--devices N` (N GPUs) for
  kernel-level work.
- Read a report with `nsys-ui`, `ncu-ui`, or query the sqlite directly:
  `sqlite3 nsys-gpu.sqlite 'select name, count(*) from CUPTI_ACTIVITY_KIND_RUNTIME group by name;'`

A committed example is `cuda/ccl-logs/nccl-20261214-230853/` (RTX 3060, one
rank, 16 MiB quick run). nsys shows the NCCL memory-pool setup dominating the
CUDA API calls - 194 `cuMemUnmap` (11.0 ms), 194 `cuMemSetAccess` (6.5 ms), 194
`cuMemCreate` (3.1 ms) - while the actual data movement is 8 `cudaMemcpy`
calls (23.6 ms, ~42% of API time) and, on the GPU timeline, 4 D2H copies
(13.0 ms), 134 H2D copies (9.6 ms), 11 D2D copies (1.1 ms) and 194 memsets.

## Measured results

CPU reference in Podman on the RTX 3060 host (6 OpenMP threads, 16 MiB per
rank buffer, quick run; figures vary run to run):

| Collective | Size | Threads | Alg. bandwidth | Bus bandwidth | Max error | Result |
|---|---:|---:|---:|---:|---:|---|
| all-reduce | 16 MiB | 6 | 2.24 GiB/s | 3.73 GiB/s | 0 | OK |

NCCL on one RTX 3060 inside Podman (CUDA 12.8.1 image, driver 595.112.07
passed through manually, 20 iterations per size):

| Size | Alg. bandwidth | Bus bandwidth |
|---:|---:|---:|
| 1 MiB | 276.9 GiB/s | 276.9 GiB/s |
| 4 MiB | 142.9 GiB/s | 142.9 GiB/s |
| 16 MiB | 151.9 GiB/s | 151.9 GiB/s |
| 64 MiB | 154.4 GiB/s | 154.4 GiB/s |
| 256 MiB | 155.1 GiB/s | 155.1 GiB/s |

With one rank bus bandwidth equals algorithm bandwidth, so these are local
round-trip numbers, not fabric numbers. The 1 MiB point is cache-resident; from
4 MiB up the all-reduce settles at ~143-155 GiB/s (roughly 40-43% of the card's
360 GB/s spec bandwidth). All collectives checked correct at the 256 MiB
payload; all-to-all and send/recv are skipped at world size 1.

RCCL was not exercised here (no AMD GPU); its script shares the harness and
only differs in compiler and image.

## Notes and caveats

- **CPU mode does not test the CCL.** NCCL/RCCL/MSCCL have no CPU collective
  path; the CPU run is the OpenMP reference in the same harness. A GPU run that
  cannot see a device fails with code `2` rather than falling back.
- **Single GPU cannot validate multi-GPU algorithms.** With one rank, MSCCL's
  algorithm search, NCCL's ring/tree selection and RCCL's fabric transports are
  not exercised. Use `--devices N` (one process, `ncclCommInitAll`) for a
  multi-rank smoke test, or launch one process per GPU for realistic transport
  behavior.
- **Multiple ranks cannot share one GPU.** NCCL compares PCI bus IDs and rejects
  duplicate devices (`Duplicate GPU detected ... both on CUDA device ...`,
  `ncclInvalidUsage`). There is no `NCCL_*` override for it, and MPS does not
  change the bus ID. Multi-rank needs multiple GPUs (or MIG, which GeForce cards
  do not support). Verified on the RTX 3060 with both `ncclCommInitAll` and two
  separate `ncclCommInitRank` processes.
- **`ncclCommInitAll` in one process** is a bring-up pattern, not a
  performance model: all ranks share one host thread and stream setup.
- **All-to-all and send/recv need at least two ranks** and are reported as
  skipped at world size 1.
- **The CPU reference allocates one full buffer per thread**, capped at
  `CCL_CPU_MAX_MB` (16 MiB) to keep memory bounded; larger sizes are skipped.
- **MSCCL build path.** `--build` clones `microsoft/msccl` and runs `make`; it
  was not exercised on this host. A prebuilt tree via `MSCCL_HOME` avoids the
  build, and the script searches it for `nccl.h` and `libmsccl.so`.
- **Images are large.** The CUDA devel image is several GB and the ROCm devel
  image more; Podman pulls them on first use.
- **Manual NVIDIA passthrough skips toolkit checks.** When CDI and the
  container toolkit are absent the scripts bind the device nodes and host
  driver libraries directly; a driver/userland mismatch then shows up as a CUDA
  or NCCL init error rather than an early toolkit warning.
- The container's `/tmp` is ephemeral; builds happen there, while trace logs are
  written under the mounted repo so they survive the run.
