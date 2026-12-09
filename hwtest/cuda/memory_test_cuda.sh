#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Advanced CUDA memory tests (best effort, read-only), the CUDA counterpart of
# ../rocm/memory_test_hip.sh.
# - Device info: compute capability, SMs, clocks and theoretical peak bandwidth
# - Largest single allocation via cudaMalloc (dedicated VRAM) and mapped
#   cudaHostAlloc (memory shared with the host)
# - Bandwidth size sweep (64 B .. 256 MiB): copy (read+write), read, write and
#   fill kernels on both heaps, with shared-heap averages shown as degradation
#   from the dedicated heap
# - CPU read/write through mapped host memory
#
# Usage: bash ./memory_test_cuda.sh [--quick]
#   --quick : one 256 MiB size, fewer iterations, small allocation cap
#
# Env:
#   CUDA_ALLOC_TEST_MAX_MB  allocation probe cap in MiB (default 4096; 256 with --quick)
#   CUDA_BW_MAX_MB          largest sweep buffer in MiB (default 256)
#   CUDA_BW_ITERS           iterations per measurement (default 5; 3 with --quick)
#   CUDA_SIZES              space-separated byte sizes overriding the sweep
#   NVCC                    CUDA compiler to use (default: nvcc)
#   NVCC_FLAGS              extra flags passed to nvcc
#
# Requires: nvcc (CUDA toolkit) and the CUDA runtime headers.

warn() { printf '\n[WARN] %s\n' "$*" >&2; }
log()  { printf '\n==> %s\n' "$*"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

quick=0
case "${1:-}" in
  --quick) quick=1 ;;
  "") ;;
  *) warn "Unknown argument '$1' (ignoring; use --quick for a fast run)" ;;
esac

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

# Locate cuda_runtime.h and add its include dir if it is not a standard one.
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
  warn "  Install the CUDA toolkit (e.g. sudo apt install cuda-toolkit) or set NVCC_FLAGS=-I<dir>."
  exit 1
fi
nvcc_flags+=("-I${cuda_include}")

if [[ "$quick" -eq 1 ]]; then
  alloc_mb="${CUDA_ALLOC_TEST_MAX_MB:-256}"
  iters="${CUDA_BW_ITERS:-3}"
else
  alloc_mb="${CUDA_ALLOC_TEST_MAX_MB:-4096}"
  iters="${CUDA_BW_ITERS:-5}"
fi
bw_max_mb="${CUDA_BW_MAX_MB:-256}"
[[ "$alloc_mb" =~ ^[0-9]+$ ]] || alloc_mb=4096
[[ "$bw_max_mb" =~ ^[0-9]+$ ]] || bw_max_mb=256
[[ "$iters" =~ ^[0-9]+$ ]] || iters=5

sizes=()
if [[ -n "${CUDA_SIZES:-}" ]]; then
  # shellcheck disable=SC2206
  sizes=(${CUDA_SIZES})
elif [[ "$quick" -eq 1 ]]; then
  sizes=($(( bw_max_mb * 1024 * 1024 )))
fi

src="$(mktemp "${TMPDIR:-/tmp}/cudamemtest.XXXXXX.cu")"
bin="${src%.cu}"
err="${src}.err"
cleanup() { rm -f "$src" "$bin" "$err"; }
trap cleanup EXIT

cat >"$src" <<'CUEOF'
#include <cuda_runtime.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <ctime>

static int can_map_host = 0;

static void human(uint64_t n, char *out, size_t outsz) {
  const char *units[] = {"B", "KiB", "MiB", "GiB", "TiB"};
  double v = (double)n;
  int u = 0;
  while (v >= 1024.0 && u < 4) { v /= 1024.0; u++; }
  std::snprintf(out, outsz, "%.1f %s", v, units[u]);
}

static double now_sec(void) {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

__global__ void k_read(const float *in, float *sink, size_t n) {
  size_t i = blockIdx.x * (size_t)blockDim.x + threadIdx.x;
  size_t stride = (size_t)gridDim.x * blockDim.x;
  float v = 0.0f;
  for (; i < n; i += stride) v += in[i];
  if (v == 1234567.0f) *sink = v; /* never true: keeps the reads */
}

__global__ void k_write(float *out, size_t n) {
  size_t i = blockIdx.x * (size_t)blockDim.x + threadIdx.x;
  size_t stride = (size_t)gridDim.x * blockDim.x;
  for (; i < n; i += stride) out[i] = 1.0f;
}

__global__ void k_copy(const float *in, float *out, size_t n) {
  size_t i = blockIdx.x * (size_t)blockDim.x + threadIdx.x;
  size_t stride = (size_t)gridDim.x * blockDim.x;
  for (; i < n; i += stride) out[i] = in[i];
}

static int reps_for(size_t bytes) {
  uint64_t target = 32ull << 20;
  uint64_t r = target / (bytes ? bytes : 1);
  if (r < 1) r = 1;
  if (r > 4096) r = 4096;
  return (int)r;
}

/* kind: 0 = read, 1 = write, 2 = copy */
static double measure_kernel(int kind, float *a, float *b, size_t nelem, int reps, int iters) {
  int threads = 256;
  int blocks = (int)((nelem + threads - 1) / threads);
  if (blocks > 65535) blocks = 65535;
  if (blocks < 1) blocks = 1;
  double best = 0.0;
  for (int it = 0; it < iters; it++) {
    if (cudaDeviceSynchronize() != cudaSuccess) return 0;
    double t0 = now_sec();
    for (int r = 0; r < reps; r++) {
      if (kind == 0) k_read<<<blocks, threads>>>(a, b, nelem);
      else if (kind == 1) k_write<<<blocks, threads>>>(b, nelem);
      else k_copy<<<blocks, threads>>>(a, b, nelem);
    }
    cudaError_t e = cudaDeviceSynchronize();
    double t1 = now_sec();
    if (e != cudaSuccess) { cudaGetLastError(); return 0; }
    double bytes = (double)nelem * sizeof(float) * reps * (kind == 2 ? 2.0 : 1.0);
    double bw = bytes / (t1 - t0);
    if (bw > best) best = bw;
  }
  return best;
}

static double measure_fill(void *p, size_t bytes, int reps, int iters) {
  double best = 0.0;
  for (int it = 0; it < iters; it++) {
    if (cudaDeviceSynchronize() != cudaSuccess) return 0;
    double t0 = now_sec();
    for (int r = 0; r < reps; r++) (void)cudaMemset(p, 0x5a, bytes);
    cudaError_t e = cudaDeviceSynchronize();
    double t1 = now_sec();
    if (e != cudaSuccess) { cudaGetLastError(); return 0; }
    double bw = (double)bytes * reps / (t1 - t0);
    if (bw > best) best = bw;
  }
  return best;
}

static double measure_host_write(void *p, size_t bytes, int iters) {
  double best = 0.0;
  for (int it = 0; it < iters; it++) {
    double t0 = now_sec();
    std::memset(p, 0x5a, bytes);
    asm volatile("" : : "r"(p) : "memory"); /* keep the write */
    double t1 = now_sec();
    if (t1 > t0) {
      double bw = (double)bytes / (t1 - t0);
      if (bw > best) best = bw;
    }
  }
  return best;
}

static double measure_host_read(void *p, size_t bytes, int iters) {
  unsigned char *dst = (unsigned char *)std::malloc(bytes);
  if (!dst) return 0;
  double best = 0.0;
  for (int it = 0; it < iters; it++) {
    double t0 = now_sec();
    std::memcpy(dst, p, bytes);
    asm volatile("" : : "r"(dst) : "memory"); /* keep the read */
    double t1 = now_sec();
    if (t1 > t0) {
      double bw = (double)bytes / (t1 - t0);
      if (bw > best) best = bw;
    }
  }
  std::free(dst);
  return best;
}

static int try_dev_alloc(size_t bytes) {
  if (bytes == 0) return 1;
  void *p = NULL;
  if (cudaMalloc(&p, bytes) != cudaSuccess) { (void)cudaGetLastError(); return 0; }
  (void)cudaFree(p);
  return 1;
}

static int try_host_alloc(size_t bytes) {
  if (bytes == 0) return 1;
  void *p = NULL;
  cudaError_t e = cudaHostAlloc(&p, bytes, cudaHostAllocMapped);
  if (e != cudaSuccess) e = cudaHostAlloc(&p, bytes, cudaHostAllocDefault);
  if (e != cudaSuccess) { (void)cudaGetLastError(); return 0; }
  (void)cudaFreeHost(p);
  return 1;
}

static uint64_t largest_alloc(int host, uint64_t upper) {
  int (*fn)(size_t) = host ? try_host_alloc : try_dev_alloc;
  if (fn((size_t)upper)) return upper;
  uint64_t lo = 0, hi = upper;
  while (lo + 1 < hi) {
    uint64_t mid = lo + (hi - lo) / 2;
    if (fn((size_t)mid)) lo = mid; else hi = mid;
  }
  return lo;
}

static uint64_t mem_available(void) {
  FILE *f = std::fopen("/proc/meminfo", "r");
  if (!f) return 0;
  char line[256];
  unsigned long long kb = 0;
  uint64_t ret = 0;
  while (std::fgets(line, sizeof(line), f)) {
    if (std::sscanf(line, "MemAvailable: %llu kB", &kb) == 1) { ret = kb * 1024ull; break; }
  }
  std::fclose(f);
  return ret;
}

struct row {
  size_t size;
  double dev_copy, dev_read, dev_write, dev_fill;
  double shared_copy, shared_read, shared_write;
};

int main(int argc, char **argv) {
  uint64_t cap = 8ull << 30;
  if (argc > 1) cap = std::strtoull(argv[1], NULL, 0);
  size_t bw_max = 256ull << 20;
  if (argc > 2) bw_max = std::strtoull(argv[2], NULL, 0);
  int iters = 5;
  if (argc > 3) iters = std::atoi(argv[3]);
  if (iters < 1) iters = 1;

  int dev = 0;
  cudaDeviceProp prop;
  cudaError_t e = cudaGetDeviceProperties(&prop, dev);
  if (e != cudaSuccess) { std::fprintf(stderr, "cudaGetDeviceProperties failed: %s\n", cudaGetErrorString(e)); return 1; }
  can_map_host = prop.canMapHostMemory;
  std::printf("device: %s (compute capability %d.%d, %s)\n", prop.name, prop.major, prop.minor,
              prop.integrated ? "integrated GPU" : "discrete GPU");
  std::printf("streaming multiprocessors (SMs): %d, max clock: %.0f MHz\n", prop.multiProcessorCount, prop.clockRate / 1000.0);
  if (prop.memoryClockRate > 0 && prop.memoryBusWidth > 0) {
    double peak = (double)prop.memoryClockRate * 1000.0 * 2.0 * (double)prop.memoryBusWidth / 8.0;
    char h[64];
    human((uint64_t)peak, h, sizeof(h));
    std::printf("memory clock: %.0f MHz, bus width: %d bits, theoretical peak: %s/s\n",
                prop.memoryClockRate / 1000.0, prop.memoryBusWidth, h);
  }
  std::printf("can map host memory: %s\n", can_map_host ? "yes" : "no");

  size_t free_b = 0, total_b = 0;
  (void)cudaMemGetInfo(&free_b, &total_b);
  {
    char hf[64], ht[64];
    human(free_b, hf, sizeof(hf));
    human(total_b, ht, sizeof(ht));
    std::printf("device memory: %s free / %s total\n", hf, ht);
  }

  uint64_t upper = free_b;
  if (cap && cap < upper) upper = cap;
  std::printf("\ndedicated VRAM (cudaMalloc):\n  testing up to ");
  { char h[64]; human(upper, h, sizeof(h)); std::printf("%s ...\n", h); }
  std::fflush(stdout);
  uint64_t got = largest_alloc(0, upper);
  { char h[64]; human(got, h, sizeof(h)); std::printf("  largest single allocation: %s%s\n", h, (got == upper && cap && upper == cap) ? " (test cap)" : ""); }

  uint64_t host_upper = mem_available();
  if (cap && cap < host_upper) host_upper = cap;
  std::printf("\nshared with host (cudaHostAlloc mapped):\n  testing up to ");
  { char h[64]; human(host_upper, h, sizeof(h)); std::printf("%s ...\n", h); }
  std::fflush(stdout);
  got = largest_alloc(1, host_upper);
  { char h[64]; human(got, h, sizeof(h)); std::printf("  largest single allocation: %s%s\n", h, (got == host_upper && cap && host_upper == cap) ? " (test cap)" : ""); }

  static const size_t default_sizes[] = {
    64ull, 4096ull, 65536ull, 262144ull, 524288ull, 1048576ull,
    4194304ull, 16777216ull, 33554432ull, 67108864ull,
    134217728ull, 268435456ull
  };
  size_t sizes[32];
  int nsizes = 0;
  for (int ai = 4; ai < argc && nsizes < 32; ai++) sizes[nsizes++] = std::strtoull(argv[ai], NULL, 0);
  if (nsizes == 0) {
    for (size_t si = 0; si < sizeof(default_sizes) / sizeof(default_sizes[0]); si++)
      sizes[nsizes++] = default_sizes[si];
  }

  row rows[32];
  int nrows = 0;
  for (int si = 0; si < nsizes; si++) {
    size_t sz = sizes[si];
    if (bw_max && sz > bw_max) continue;
    row r;
    std::memset(&r, 0, sizeof(r));
    r.size = sz;
    size_t nelem = sz / sizeof(float);
    if (nelem < 1) nelem = 1;
    int reps = reps_for(sz);

    float *da = NULL, *db = NULL;
    if (cudaMalloc(&da, nelem * sizeof(float)) == cudaSuccess &&
        cudaMalloc(&db, nelem * sizeof(float)) == cudaSuccess) {
      r.dev_copy = measure_kernel(2, da, db, nelem, reps, iters);
      r.dev_read = measure_kernel(0, da, db, nelem, reps, iters);
      r.dev_write = measure_kernel(1, da, db, nelem, reps, iters);
      r.dev_fill = measure_fill(da, nelem * sizeof(float), reps, iters);
    }
    if (db) (void)cudaFree(db);
    if (da) (void)cudaFree(da);

    float *ha = NULL, *hb = NULL, *hda = NULL, *hdb = NULL;
    if (cudaHostAlloc(&ha, nelem * sizeof(float), cudaHostAllocMapped) == cudaSuccess &&
        cudaHostAlloc(&hb, nelem * sizeof(float), cudaHostAllocMapped) == cudaSuccess) {
      if (can_map_host &&
          cudaHostGetDevicePointer((void **)&hda, ha, 0) == cudaSuccess &&
          cudaHostGetDevicePointer((void **)&hdb, hb, 0) == cudaSuccess) {
        r.shared_copy = measure_kernel(2, hda, hdb, nelem, reps, iters);
        r.shared_read = measure_kernel(0, hda, hdb, nelem, reps, iters);
        r.shared_write = measure_kernel(1, hda, hdb, nelem, reps, iters);
      }
    }
    if (hb) (void)cudaFreeHost(hb);
    if (ha) (void)cudaFreeHost(ha);
    rows[nrows++] = r;
  }

  std::printf("\nMemory bandwidth by buffer size (copy = read+write, best of %d):\n", iters);
  char c_size[32][16], c_dc[32][16], c_dr[32][16], c_dw[32][16], c_df[32][16];
  char c_sc[32][16], c_sr[32][16], c_sw[32][16];
  int w_size = 4, w_dc = 8, w_dr = 8, w_dw = 9, w_df = 8, w_sc = 11, w_sr = 10, w_sw = 11;
  double sum_copy = 0, sum_read = 0, sum_write = 0;
  int nsum = 0;
  for (int ri = 0; ri < nrows; ri++) {
    row *r = &rows[ri];
    human(r->size, c_size[ri], sizeof(c_size[ri]));
    human((uint64_t)r->dev_copy, c_dc[ri], sizeof(c_dc[ri]));
    human((uint64_t)r->dev_read, c_dr[ri], sizeof(c_dr[ri]));
    human((uint64_t)r->dev_write, c_dw[ri], sizeof(c_dw[ri]));
    human((uint64_t)r->dev_fill, c_df[ri], sizeof(c_df[ri]));
    human((uint64_t)r->shared_copy, c_sc[ri], sizeof(c_sc[ri]));
    human((uint64_t)r->shared_read, c_sr[ri], sizeof(c_sr[ri]));
    human((uint64_t)r->shared_write, c_sw[ri], sizeof(c_sw[ri]));

    int l;
    l = (int)std::strlen(c_size[ri]); if (l > w_size) w_size = l;
    l = (int)std::strlen(c_dc[ri]); if (l > w_dc) w_dc = l;
    l = (int)std::strlen(c_dr[ri]); if (l > w_dr) w_dr = l;
    l = (int)std::strlen(c_dw[ri]); if (l > w_dw) w_dw = l;
    l = (int)std::strlen(c_df[ri]); if (l > w_df) w_df = l;
    l = (int)std::strlen(c_sc[ri]); if (l > w_sc) w_sc = l;
    l = (int)std::strlen(c_sr[ri]); if (l > w_sr) w_sr = l;
    l = (int)std::strlen(c_sw[ri]); if (l > w_sw) w_sw = l;

    if (r->size >= (4ull << 20) && r->dev_copy > 0 && r->shared_copy > 0 &&
        r->dev_read > 0 && r->shared_read > 0 && r->dev_write > 0 && r->shared_write > 0) {
      sum_copy += r->shared_copy / r->dev_copy - 1.0;
      sum_read += r->shared_read / r->dev_read - 1.0;
      sum_write += r->shared_write / r->dev_write - 1.0;
      nsum++;
    }
  }
  std::printf("  %-*s  %*s  %*s  %*s  %*s  %*s  %*s  %*s\n",
              w_size, "size", w_dc, "dev copy", w_dr, "dev read", w_dw, "dev write", w_df, "dev fill",
              w_sc, "shared copy", w_sr, "shared read", w_sw, "shared write");
  for (int ri = 0; ri < nrows; ri++) {
    std::printf("  %-*s  %*s  %*s  %*s  %*s  %*s  %*s  %*s\n",
                w_size, c_size[ri], w_dc, c_dc[ri], w_dr, c_dr[ri], w_dw, c_dw[ri], w_df, c_df[ri],
                w_sc, c_sc[ri], w_sr, c_sr[ri], w_sw, c_sw[ri]);
  }
  if (nsum > 0) {
    std::printf("  shared-memory penalty vs dedicated (sizes >= 4 MiB, average): copy %+.1f%%, read %+.1f%%, write %+.1f%%\n",
                sum_copy / nsum * 100.0, sum_read / nsum * 100.0, sum_write / nsum * 100.0);
  }

  size_t hsz = bw_max ? bw_max : (64ull << 20);
  if (hsz > (64ull << 20)) hsz = 64ull << 20;
  void *hp = NULL;
  if (cudaHostAlloc(&hp, hsz, cudaHostAllocMapped) == cudaSuccess) {
    double hr = measure_host_read(hp, hsz, 3);
    double hw = measure_host_write(hp, hsz, 3);
    char hs[16], h1[16], h2[16];
    human(hsz, hs, sizeof(hs));
    human((uint64_t)hr, h1, sizeof(h1));
    human((uint64_t)hw, h2, sizeof(h2));
    std::printf("  host mapped access (%s): read %s/s, write %s/s\n", hs, h1, h2);
    (void)cudaFreeHost(hp);
  }

  std::printf("\nTakeaways:\n");
  if (nsum > 0) {
    double avg_copy = sum_copy / nsum * 100.0;
    double avg_read = sum_read / nsum * 100.0;
    double avg_write = sum_write / nsum * 100.0;
    std::printf("  - shared vs dedicated GPU bandwidth (>= 4 MiB): copy %+.1f%%, read %+.1f%%, write %+.1f%%",
                avg_copy, avg_read, avg_write);
    if (avg_copy > -10.0 && avg_read > -10.0 && avg_write > -10.0)
      std::printf(" -> no meaningful penalty for GPU work\n");
    else
      std::printf(" -> prefer dedicated memory for GPU work\n");
  }
  if (prop.integrated)
    std::printf("  - integrated GPU: dedicated and shared heaps are the same system RAM\n");
  if (!can_map_host)
    std::printf("  - device cannot map host memory: shared GPU bandwidth tests were skipped\n");

  (void)cudaDeviceReset();
  return 0;
}
CUEOF

log "Compiling CUDA memory test..."
if ! "$nvcc_bin" "${nvcc_flags[@]}" -O2 -o "$bin" "$src" 2>"$err"; then
  warn "Could not compile the CUDA memory test:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Running CUDA memory tests ($([[ "$quick" -eq 1 ]] && echo quick || echo full) mode)..."
rc=0
if [[ "${#sizes[@]}" -gt 0 ]]; then
  "$bin" $(( alloc_mb * 1024 * 1024 )) $(( bw_max_mb * 1024 * 1024 )) "$iters" "${sizes[@]}" || rc=$?
else
  "$bin" $(( alloc_mb * 1024 * 1024 )) $(( bw_max_mb * 1024 * 1024 )) "$iters" || rc=$?
fi
if [[ "$rc" -ne 0 ]]; then
  warn "CUDA memory test exited with rc=$rc"
fi
exit "$rc"
