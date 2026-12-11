#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Ping-pong (host <-> device migration) test for HIP managed memory,
# the HIP/ROCm counterpart of pingpong_cuda.sh.
# - Bounces a hipMallocManaged buffer between GPU and CPU
# - Two mechanisms: fault-driven (page faults) and prefetch-driven
#   (hipMemPrefetchAsync)
# - Prints one machine-readable row per mechanism and size:
#     pingpong <mechanism> <size_bytes> <h2d_gib_s> <d2h_gib_s> <h2d_ms> <d2h_ms>
#   h2d = migration to the GPU (GPU phase), d2h = migration back to the CPU.
#
# Usage: bash ./pingpong_hip.sh [--quick]
#   --quick : one 256 MiB size (default sizes: 64 256 1024 MiB)
#
# Env:
#   PP_SIZES_MB  space-separated sizes in MiB (overrides the defaults)
#   PP_ITERS     iterations per mechanism (default 5)
#   HIPCC        HIP compiler (default hipcc)
#   HIP_FLAGS    extra flags passed to hipcc
#
# Requires: hipcc and the HIP runtime headers (ROCm).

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

hipcc_bin="${HIPCC:-hipcc}"
if ! have_cmd "$hipcc_bin"; then
  warn "HIP compiler '$hipcc_bin' not found (install ROCm)."
  exit 1
fi

hip_flags=()
if [[ -n "${HIP_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  hip_flags=(${HIP_FLAGS})
fi

# Locate the HIP headers and add their include dir if hipcc does not find them.
hip_include=""
for d in /opt/rocm/include /opt/rocm/*/include /usr/local/include /usr/include; do
  if [[ -e "$d/hip/hip_runtime.h" ]]; then
    hip_include="$d"
    break
  fi
done
# Last resort: headers unpacked outside /opt/rocm (e.g. extracted from packages).
[[ -z "$hip_include" && -e /tmp/hipdev/opt/rocm/core-10.2/include/hip/hip_runtime.h ]] && hip_include=/tmp/hipdev/opt/rocm/core-10.2/include
[[ -n "$hip_include" ]] && hip_flags+=("-I${hip_include}")
if [[ -z "$hip_include" ]]; then
  warn "HIP headers not found (hip/hip_runtime.h)."
  warn "  Install the HIP development packages (e.g. amdrocm-runtime-dev rocm-dev),"
  warn "  or set HIP_FLAGS=-I<dir containing hip/hip_runtime.h>."
  exit 1
fi

src="$(mktemp "${TMPDIR:-/tmp}/pphip.XXXXXX.cpp")"
bin="${src%.cpp}"
err="${src}.err"
cleanup() { rm -f "$src" "$bin" "$err"; }
trap cleanup EXIT

cat >"$src" <<'HIPEOF'
#include <hip/hip_runtime.h>
#include <cstdio>
#include <cstdlib>
#include <ctime>

#define HIP_CHECK(x) do { hipError_t _e = (x); \
  if (_e != hipSuccess) { \
    std::fprintf(stderr, "HIP error %s at %s:%d\n", hipGetErrorString(_e), __FILE__, __LINE__); \
    std::exit(1); } } while (0)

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

int main(int argc, char **argv) {
  int iters = (argc > 1) ? std::atoi(argv[1]) : 5;
  if (iters < 1) iters = 1;

  hipDeviceProp_t prop;
  HIP_CHECK(hipGetDeviceProperties(&prop, 0));
  std::printf("device: %s (%s)\n", prop.name, prop.gcnArchName);
  std::printf("managed memory: %s\n", prop.managedMemory ? "yes" : "no");

  for (int ai = 2; ai < argc; ai++) {
    size_t mib = std::strtoull(argv[ai], NULL, 0);
    size_t bytes = mib << 20;
    size_t n = bytes / sizeof(float);
    double gib = (double)bytes / (1024.0 * 1024.0 * 1024.0);

    float *p = NULL;
    HIP_CHECK(hipMallocManaged(&p, bytes));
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
        if (mode) HIP_CHECK(hipMemPrefetchAsync(p, bytes, 0));
        gpu_touch<<<blocks, threads>>>(p, n);
        HIP_CHECK(hipDeviceSynchronize());
        double t1 = now_sec();

        if (mode) {
          HIP_CHECK(hipMemPrefetchAsync(p, bytes, hipCpuDeviceId));
          HIP_CHECK(hipDeviceSynchronize());
        }
        cpu_touch(p, n);
        double t2 = now_sec();

        if (t1 - t0 < best_gpu) best_gpu = t1 - t0;
        if (t2 - t1 < best_cpu) best_cpu = t2 - t1;
      }
      std::printf("pingpong %s %zu %.2f %.2f %.2f %.2f\n", name, bytes,
                  gib / best_gpu, gib / best_cpu, best_gpu * 1e3, best_cpu * 1e3);
    }
    HIP_CHECK(hipFree(p));
  }
  return 0;
}
HIPEOF

log "Compiling HIP ping-pong test..."
if ! "$hipcc_bin" "${hip_flags[@]}" -O2 -o "$bin" "$src" 2>"$err"; then
  warn "Could not compile the HIP ping-pong test:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Running HIP ping-pong test ($([[ "$quick" -eq 1 ]] && echo quick || echo full) mode, ${iters} iters)..."
rc=0
"$bin" "$iters" "${sizes[@]}" || rc=$?
if [[ "$rc" -ne 0 ]]; then
  warn "HIP ping-pong test exited with rc=$rc"
fi
exit "$rc"
