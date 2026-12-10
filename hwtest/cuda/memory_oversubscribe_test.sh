#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Probe whether cudaMalloc can exceed the GPU's dedicated VRAM on WSL2 by
# spilling into the Windows "shared GPU memory" pool (system RAM), or whether
# it fails at the dedicated limit.
#
# It allocates chunks with cudaMalloc and keeps them alive, writing to every
# chunk with cudaMemset. For each chunk it reports the write bandwidth and the
# free/total memory reported by cudaMemGetInfo. After the allocation phase it
# writes to every chunk a second time, so a chunk that was paged out to shared
# memory shows up as a bandwidth drop.
#
# Do not run this while doing GPU work you care about: it deliberately
# overcommits GPU memory and can make the desktop/WSL sluggish.
#
# Usage: bash ./memory_oversubscribe_test.sh [options]
#   --max-mb N     stop after N MiB allocated (default 20480 = 20 GiB)
#   --chunk-mb N   allocation chunk size (default 1024 = 1 GiB)
#   --iters N      memset iterations per measurement, best is used (default 3)
#
# Env: OVS_MAX_MB, OVS_CHUNK_MB, OVS_ITERS, NVCC, NVCC_FLAGS
#
# Requires: nvcc (CUDA toolkit) and the CUDA runtime headers.

warn() { printf '\n[WARN] %s\n' "$*" >&2; }
log()  { printf '\n==> %s\n' "$*"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

max_mb="${OVS_MAX_MB:-20480}"
chunk_mb="${OVS_CHUNK_MB:-1024}"
iters="${OVS_ITERS:-3}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --max-mb)   [[ $# -ge 2 ]] || { warn "--max-mb needs a value"; exit 1; }; max_mb="$2"; shift 2 ;;
    --chunk-mb) [[ $# -ge 2 ]] || { warn "--chunk-mb needs a value"; exit 1; }; chunk_mb="$2"; shift 2 ;;
    --iters)    [[ $# -ge 2 ]] || { warn "--iters needs a value"; exit 1; }; iters="$2"; shift 2 ;;
    -h|--help)
      sed -n '/^# Usage:/,/^# Requires:/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) warn "Unknown argument '$1'"; exit 1 ;;
  esac
done

[[ "$max_mb" =~ ^[0-9]+$ && "$max_mb" -gt 0 ]] || { warn "--max-mb must be a positive integer"; exit 1; }
[[ "$chunk_mb" =~ ^[0-9]+$ && "$chunk_mb" -gt 0 ]] || { warn "--chunk-mb must be a positive integer"; exit 1; }
[[ "$iters" =~ ^[0-9]+$ && "$iters" -gt 0 ]] || { warn "--iters must be a positive integer"; exit 1; }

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
  warn "  Install the CUDA toolkit or set NVCC_FLAGS=-I<dir>."
  exit 1
fi
nvcc_flags+=("-I${cuda_include}")

src="$(mktemp "${TMPDIR:-/tmp}/cudaovs.XXXXXX.cu")"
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

static void human(uint64_t n, char *out, size_t outsz) {
  const char *units[] = {"B", "KiB", "MiB", "GiB", "TiB"};
  double v = (double)n;
  int u = 0;
  while (v >= 1024.0 && u < 4) { v /= 1024.0; u++; }
  std::snprintf(out, outsz, "%.2f %s", v, units[u]);
}

// Write the whole buffer `iters` times and return the best bandwidth in GiB/s.
// On failure returns 0 and sets *err.
static double fill_best(void *p, size_t bytes, int iters, const char **err) {
  cudaEvent_t start, stop;
  if (cudaEventCreate(&start) != cudaSuccess || cudaEventCreate(&stop) != cudaSuccess) {
    *err = "cudaEventCreate failed";
    return 0.0;
  }
  double best_ms = 0.0;
  int ok = 0;
  for (int i = 0; i < iters; i++) {
    cudaEventRecord(start);
    cudaError_t e = cudaMemset(p, 0, bytes);
    cudaEventRecord(stop);
    if (e != cudaSuccess) {
      *err = cudaGetErrorString(e);
      (void)cudaGetLastError();
      break;
    }
    e = cudaEventSynchronize(stop);
    if (e != cudaSuccess) {
      *err = cudaGetErrorString(e);
      (void)cudaGetLastError();
      break;
    }
    float ms = 0.0f;
    cudaEventElapsedTime(&ms, start, stop);
    if (!ok || ms < best_ms) best_ms = ms;
    ok = 1;
  }
  cudaEventDestroy(start);
  cudaEventDestroy(stop);
  if (!ok || best_ms <= 0.0) return 0.0;
  return ((double)bytes / (1024.0 * 1024.0 * 1024.0)) / (best_ms / 1000.0);
}

int main(int argc, char **argv) {
  size_t max_bytes = 20ull << 30;
  size_t chunk_bytes = 1ull << 30;
  int iters = 3;
  if (argc > 1) max_bytes = (size_t)std::strtoull(argv[1], NULL, 0) << 20;
  if (argc > 2) chunk_bytes = (size_t)std::strtoull(argv[2], NULL, 0) << 20;
  if (argc > 3) iters = std::atoi(argv[3]);
  if (chunk_bytes == 0) chunk_bytes = 1ull << 30;
  if (iters < 1) iters = 1;

  cudaDeviceProp prop;
  cudaError_t e = cudaGetDeviceProperties(&prop, 0);
  if (e != cudaSuccess) {
    std::fprintf(stderr, "cudaGetDeviceProperties failed: %s\n", cudaGetErrorString(e));
    return 1;
  }

  size_t free_b = 0, total_b = 0;
  (void)cudaMemGetInfo(&free_b, &total_b);
  char ht[64], hf[64];
  human(total_b, ht, sizeof(ht));
  human(free_b, hf, sizeof(hf));

  std::printf("device: %s (compute capability %d.%d, %s)\n",
              prop.name, prop.major, prop.minor,
              prop.integrated ? "integrated GPU" : "discrete GPU");
  std::printf("dedicated memory: %s total, %s free (cudaMemGetInfo)\n", ht, hf);
  std::printf("probe: %zu MiB chunks, cap %zu MiB, best of %d\n\n",
              chunk_bytes >> 20, max_bytes >> 20, iters);
  std::fflush(stdout);

  enum { MAX_CHUNKS = 512 };
  void *allocs[MAX_CHUNKS];
  size_t sizes[MAX_CHUNKS];
  double first_bw[MAX_CHUNKS];
  size_t allocated = 0;
  int chunks = 0;
  int first_slow = -1;
  const double slow_gib_s = 50.0;

  while (allocated < max_bytes && chunks < MAX_CHUNKS) {
    size_t want = chunk_bytes;
    if (want > max_bytes - allocated) want = max_bytes - allocated;
    void *p = NULL;
    e = cudaMalloc(&p, want);
    if (e != cudaSuccess) {
      (void)cudaGetLastError();
      std::printf("chunk %2d: +%zu MiB FAILED at %.2f GiB total: %s\n",
                  chunks + 1, want >> 20, (double)allocated / 1073741824.0,
                  cudaGetErrorString(e));
      break;
    }

    const char *ferr = "";
    double bw = fill_best(p, want, iters, &ferr);
    if (bw <= 0.0) {
      std::printf("chunk %2d: +%zu MiB allocated but writing failed: %s\n",
                  chunks + 1, want >> 20, ferr);
      (void)cudaFree(p);
      break;
    }

    size_t f = 0, t = 0;
    (void)cudaMemGetInfo(&f, &t);
    std::printf("chunk %2d: +%zu MiB -> %6.2f GiB total | write %7.1f GiB/s | free %6.2f GiB%s\n",
                chunks + 1, want >> 20, (double)(allocated + want) / 1073741824.0,
                bw, (double)f / 1073741824.0, bw < slow_gib_s ? "  <- slow" : "");
    std::fflush(stdout);

    allocs[chunks] = p;
    sizes[chunks] = want;
    first_bw[chunks] = bw;
    allocated += want;
    chunks++;
    if (first_slow < 0 && bw < slow_gib_s) first_slow = chunks - 1;
  }

  if (chunks > 1) {
    std::printf("\nsecond pass (detect paging/eviction):\n");
    for (int i = 0; i < chunks; i++) {
      const char *ferr = "";
      double bw = fill_best(allocs[i], sizes[i], iters, &ferr);
      if (bw <= 0.0) {
        std::printf("  chunk %2d: write failed: %s\n", i + 1, ferr);
        continue;
      }
      std::printf("  chunk %2d: write %7.1f GiB/s (first pass %7.1f GiB/s)\n",
                  i + 1, bw, first_bw[i]);
      if (first_slow < 0 && bw < slow_gib_s) first_slow = i;
    }
  }

  std::printf("\nsummary:\n");
  std::printf("  allocated %.2f GiB in %d chunk(s); device reports %.2f GiB dedicated\n",
              (double)allocated / 1073741824.0, chunks, (double)total_b / 1073741824.0);
  if (allocated > total_b) {
    std::printf("  -> exceeded dedicated VRAM by %.2f GiB: the driver backed the rest with shared memory\n",
                (double)(allocated - total_b) / 1073741824.0);
  } else if (chunks > 0 && allocated < max_bytes) {
    std::printf("  -> stopped at the dedicated limit; no shared-memory spill was possible\n");
  } else if (chunks > 0) {
    std::printf("  -> reached the probe cap; raise --max-mb to test further\n");
  }
  if (first_slow >= 0) {
    std::printf("  -> chunk %d was slower than %.0f GiB/s (shared-memory-speed writes)\n",
                first_slow + 1, slow_gib_s);
  } else if (chunks > 0) {
    std::printf("  -> every write stayed above %.0f GiB/s (dedicated-memory speed)\n", slow_gib_s);
  }

  for (int i = 0; i < chunks; i++) (void)cudaFree(allocs[i]);
  (void)cudaDeviceReset();
  return 0;
}
CUEOF

log "Compiling CUDA oversubscription probe..."
if ! "$nvcc_bin" "${nvcc_flags[@]}" -O2 -o "$bin" "$src" 2>"$err"; then
  warn "Could not compile the probe:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Probing GPU memory oversubscription (cap ${max_mb} MiB, chunk ${chunk_mb} MiB)..."
rc=0
"$bin" "$max_mb" "$chunk_mb" "$iters" || rc=$?
if [[ "$rc" -ne 0 ]]; then
  warn "oversubscription probe exited with rc=$rc"
fi
exit "$rc"
