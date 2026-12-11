#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Ping-pong (host <-> device) test through SYCL USM, working on any SYCL
# backend (Intel oneAPI/Level Zero, AMD ROCm, NVIDIA CUDA, ...).
# Copies a buffer device-ward and back with queue::memcpy, best of N.
# - Prints one machine-readable row per size:
#     pingpong memcpy <size_bytes> <h2d_gib_s> <d2h_gib_s> <h2d_ms> <d2h_ms>
#
# Usage: bash ./pingpong_sycl.sh [--quick]
#   --quick : one 256 MiB size (default sizes: 64 256 1024 MiB)
#
# Env:
#   PP_SIZES_MB   space-separated sizes in MiB (overrides the defaults)
#   PP_ITERS      iterations per direction (default 5)
#   SYCL_COMPILER SYCL compiler (default: icpx, else dpcpp)
#   SYCL_FLAGS    extra flags passed to the SYCL compiler
#
# Requires: a SYCL compiler (icpx/dpcpp) and its runtime.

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

sycl_bin="${SYCL_COMPILER:-}"
if [[ -z "$sycl_bin" ]]; then
  if have_cmd icpx; then sycl_bin=icpx
  elif have_cmd dpcpp; then sycl_bin=dpcpp
  fi
fi
if [[ -z "$sycl_bin" ]] || ! have_cmd "$sycl_bin"; then
  warn "No SYCL compiler found (icpx/dpcpp). Install oneAPI DPC++ or set SYCL_COMPILER."
  exit 1
fi

sycl_flags=(-fsycl)
if [[ -n "${SYCL_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  sycl_flags+=(${SYCL_FLAGS})
fi

src="$(mktemp "${TMPDIR:-/tmp}/ppsycl.XXXXXX.cpp")"
bin="${src%.cpp}"
err="${src}.err"
cleanup() { rm -f "$src" "$bin" "$err"; }
trap cleanup EXIT

cat >"$src" <<'SYCLOF'
#include <sycl/sycl.hpp>
#include <cstdio>
#include <cstdlib>
#include <ctime>

using namespace sycl;

static double now_sec(void) {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

int main(int argc, char **argv) {
  int iters = (argc > 1) ? std::atoi(argv[1]) : 5;
  if (iters < 1) iters = 1;

  queue q;
  device dev = q.get_device();
  std::printf("device: %s\n", dev.get_info<info::device::name>().c_str());
  bool usm_host = dev.has(aspect::usm_host_allocations);

  for (int ai = 2; ai < argc; ai++) {
    size_t mib = std::strtoull(argv[ai], NULL, 0);
    size_t bytes = mib << 20;
    size_t count = bytes / sizeof(float);
    double gib = (double)bytes / (1024.0 * 1024.0 * 1024.0);

    float *d = malloc_device<float>(count, q);
    float *h = usm_host ? malloc_host<float>(count, q) : new float[count];
    for (size_t i = 0; i < count; i++) h[i] = 1.0f;
    q.memcpy(d, h, bytes).wait();
    q.memcpy(h, d, bytes).wait();

    double best_h2d = 1e30, best_d2h = 1e30;
    for (int it = 0; it < iters; it++) {
      double t0 = now_sec();
      q.memcpy(d, h, bytes).wait();
      double t1 = now_sec();
      q.memcpy(h, d, bytes).wait();
      double t2 = now_sec();
      if (t1 - t0 < best_h2d) best_h2d = t1 - t0;
      if (t2 - t1 < best_d2h) best_d2h = t2 - t1;
    }
    std::printf("pingpong memcpy %zu %.2f %.2f %.2f %.2f\n", bytes,
                gib / best_h2d, gib / best_d2h, best_h2d * 1e3, best_d2h * 1e3);

    free(d, q);
    if (usm_host) free(h, q); else delete[] h;
  }
  return 0;
}
SYCLOF

log "Compiling SYCL ping-pong test..."
if ! "$sycl_bin" "${sycl_flags[@]}" -O2 -o "$bin" "$src" 2>"$err"; then
  warn "Could not compile the SYCL ping-pong test:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Running SYCL ping-pong test ($([[ "$quick" -eq 1 ]] && echo quick || echo full) mode, ${iters} iters)..."
rc=0
"$bin" "$iters" "${sizes[@]}" || rc=$?
if [[ "$rc" -ne 0 ]]; then
  warn "SYCL ping-pong test exited with rc=$rc"
fi
exit "$rc"
