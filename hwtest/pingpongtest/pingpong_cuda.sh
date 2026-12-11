#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Ping-pong (host <-> device migration) test for CUDA managed memory (UVM),
# the CUDA counterpart of ../pingpongtest/pingpong_hip.sh,
# ../pingpongtest/pingpong_vulkan.sh and ../pingpongtest/pingpong_sycl.sh.
# - Bounces a cudaMallocManaged buffer between GPU and CPU
# - Two mechanisms: fault-driven (UVM page faults) and prefetch-driven
#   (cudaMemPrefetchAsync, copy engines)
# - Prints one machine-readable row per mechanism and size:
#     pingpong <mechanism> <size_bytes> <h2d_gib_s> <d2h_gib_s> <h2d_ms> <d2h_ms>
#   h2d = migration to the GPU (GPU phase), d2h = migration back to the CPU.
#
# Usage: bash ./pingpong_cuda.sh [--quick]
#   --quick : one 256 MiB size (default sizes: 64 256 1024 MiB)
#
# Env:
#   PP_SIZES_MB  space-separated sizes in MiB (overrides the defaults)
#   PP_ITERS     iterations per mechanism (default 5)
#   NVCC         CUDA compiler (default nvcc)
#   NVCC_FLAGS   extra flags passed to nvcc
#
# Requires: nvcc and the CUDA runtime headers.

warn() { printf '\n[WARN] %s\n' "$*" >&2; }
log()  { printf '\n==> %s\n' "$*"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

quick=0
case "${1:-}" in
  --quick) quick=1 ;;
  "") ;;
  *) warn "Unknown argument '$1' (ignoring; use --quick for a fast run)" ;;
esac

iters="${PP_ITERS:-5}"
[[ "$iters" =~ ^[0-9]+$ ]] && (( iters > 0 )) || iters=5

if [[ -n "${PP_SIZES_MB:-}" ]]; then
  # shellcheck disable=SC2206
  sizes=(${PP_SIZES_MB})
elif [[ "$quick" -eq 1 ]]; then
  sizes=(256)
else
  sizes=(64 256 1024)
fi
for s in "${sizes[@]}"; do
  [[ "$s" =~ ^[0-9]+$ ]] || { warn "invalid size '$s' in PP_SIZES_MB"; exit 1; }
done

nvcc_bin="${NVCC:-nvcc}"
if ! have_cmd "$nvcc_bin"; then
  warn "CUDA compiler '$nvcc_bin' not found (install the CUDA toolkit)."
  exit 1
fi

nvcc_flags=()
if [[ -n "${NVCC_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  nvcc_flags=(${NVCC_FLAGS})
fi

cuda_include=""
for d in "${CUDA_HOME:-}/include" /usr/local/cuda/include /usr/include /usr/local/include; do
  [[ -n "$d" ]] || continue
  if [[ -e "$d/cuda_runtime.h" ]]; then
    cuda_include="$d"
    break
  fi
done
if [[ -z "$cuda_include" ]]; then
  warn "CUDA headers not found (cuda_runtime.h)."
  warn "  Install the CUDA toolkit (e.g. sudo apt install nvidia-cuda-toolkit) or set NVCC_FLAGS=-I<dir>."
  exit 1
fi
nvcc_flags+=("-I${cuda_include}")

src="$(mktemp "${TMPDIR:-/tmp}/ppcuda.XXXXXX.cu")"
bin="${src%.cu}"
err="${src}.err"
cleanup() { rm -f "$src" "$bin" "$err"; }
trap cleanup EXIT

cat >"$src" <<'CUEOF'
#include <cuda_runtime.h>
#include <cstdio>
#include <cstdlib>
#include <ctime>

static double now_sec(void) {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

__global__ void gpu_touch(float *p, size_t n) {
  size_t i = blockIdx.x * (size_t)blockDim.x + threadIdx.x;
  size_t stride = (size_t)gridDim.x * blockDim.x;
  for (; i < n; i += stride) p[i] = p[i] * 1.000001f + 0.5f;
}

static void cpu_touch(float *p, size_t n) {
  for (size_t i = 0; i < n; i++) p[i] = p[i] * 1.000001f + 0.5f;
}

static void check(cudaError_t e, const char *what) {
  if (e != cudaSuccess) {
    std::fprintf(stderr, "%s: %s\n", what, cudaGetErrorString(e));
    std::exit(1);
  }
}

int main(int argc, char **argv) {
  int iters = (argc > 1) ? std::atoi(argv[1]) : 5;
  if (iters < 1) iters = 1;

  cudaDeviceProp prop;
  check(cudaGetDeviceProperties(&prop, 0), "get device properties");
  std::printf("device: %s (sm_%d%d)\n", prop.name, prop.major, prop.minor);
  std::printf("concurrent managed access: %s\n", prop.concurrentManagedAccess ? "yes" : "no");

  for (int ai = 2; ai < argc; ai++) {
    size_t mib = std::strtoull(argv[ai], NULL, 0);
    size_t bytes = mib << 20;
    size_t n = bytes / sizeof(float);
    double gib = (double)bytes / (1024.0 * 1024.0 * 1024.0);

    float *p = NULL;
    check(cudaMallocManaged(&p, bytes), "cudaMallocManaged");
    for (size_t i = 0; i < n; i++) p[i] = 1.0f;

    int threads = 256;
    int blocks = (int)((n + threads - 1) / threads);
    if (blocks > 65535) blocks = 65535;
    if (blocks < 1) blocks = 1;

    for (int mode = 0; mode < 2; mode++) {
      const char *name = mode ? "prefetch" : "managed";
      double best_gpu = 1e30, best_cpu = 1e30;
      for (int it = 0; it < iters; it++) {
        double t0 = now_sec();
        if (mode) check(cudaMemPrefetchAsync(p, bytes, 0), "prefetch to gpu");
        gpu_touch<<<blocks, threads>>>(p, n);
        check(cudaDeviceSynchronize(), "gpu sync");
        double t1 = now_sec();

        if (mode) {
          check(cudaMemPrefetchAsync(p, bytes, cudaCpuDeviceId), "prefetch to cpu");
          check(cudaDeviceSynchronize(), "prefetch sync");
        }
        cpu_touch(p, n);
        double t2 = now_sec();

        if (t1 - t0 < best_gpu) best_gpu = t1 - t0;
        if (t2 - t1 < best_cpu) best_cpu = t2 - t1;
      }
      std::printf("pingpong %s %zu %.2f %.2f %.2f %.2f\n", name, bytes,
                  gib / best_gpu, gib / best_cpu, best_gpu * 1e3, best_cpu * 1e3);
    }
    check(cudaFree(p), "cudaFree");
  }
  return 0;
}
CUEOF

log "Compiling CUDA ping-pong test..."
if ! "$nvcc_bin" "${nvcc_flags[@]}" -O2 -o "$bin" "$src" 2>"$err"; then
  warn "Could not compile the CUDA ping-pong test:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Running CUDA ping-pong test ($([[ "$quick" -eq 1 ]] && echo quick || echo full) mode, ${iters} iters)..."
rc=0
"$bin" "$iters" "${sizes[@]}" || rc=$?
if [[ "$rc" -ne 0 ]]; then
  warn "CUDA ping-pong test exited with rc=$rc"
fi
exit "$rc"
