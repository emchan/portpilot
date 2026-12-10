#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Vector (FMA) vs matrix (tensor core) compute sweep for NVIDIA GPUs, using
# cuBLAS GEMM (the CUDA counterpart of ../rocm/test_vector_vs_matrix.sh).
# - fp32 exercises the vector FMA path
# - fp16/bf16/int8 use the tensor cores on Volta+ (Turing/Ampere/Ada/Hopper)
# Prints a tab-justified table of TFLOPS per GEMM size and the matrix-path
# speedup over fp32, plus takeaways.
#
# Usage: bash ./test_vector_vs_matrix.sh [--quick]
#   --quick : smaller GEMM sizes, fewer iterations
#
# Env:
#   GEMM_SIZES  space-separated GEMM shapes, each N (for NxNxN) or MxNxK
#               (default squares 128..8192 plus thin/fat shapes;
#               "256 1024" with --quick)
#   GEMM_ITERS  timed iterations per GEMM, best taken (default 5; 3 with --quick)
#   NVCC        CUDA compiler (default nvcc)
#   NVCC_FLAGS  extra flags for nvcc (e.g. -arch=sm_86, include dirs)
#
# Requires: nvcc, CUDA runtime headers and cuBLAS headers/library.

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

if [[ "$quick" -eq 1 ]]; then
  default_sizes="256 1024"
  gemm_iters="${GEMM_ITERS:-3}"
else
  default_sizes="128 256 512 1024 2048 4096 8192 8192x128x8192 128x8192x8192 8192x8192x128"
  gemm_iters="${GEMM_ITERS:-5}"
fi
# shellcheck disable=SC2206
gemm_sizes=(${GEMM_SIZES:-$default_sizes})
[[ "$gemm_iters" =~ ^[0-9]+$ ]] || gemm_iters=5

nvcc_flags=()
if [[ -n "${NVCC_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  nvcc_flags=(${NVCC_FLAGS})
fi

# Locate the CUDA runtime and cuBLAS headers (distro packages use /usr/include,
# the NVIDIA runfile installer uses /usr/local/cuda/include).
cuda_include=""
blas_include=""
for d in "${CUDA_HOME:-}/include" /usr/local/cuda/include /usr/include /usr/local/include; do
  [[ -n "$d" ]] || continue
  [[ -z "$cuda_include" && -e "$d/cuda_runtime.h" ]] && cuda_include="$d"
  [[ -z "$blas_include" && -e "$d/cublas_v2.h" ]] && blas_include="$d"
done
[[ -n "$cuda_include" ]] && nvcc_flags+=("-I${cuda_include}")
[[ -n "$blas_include" && "$blas_include" != "$cuda_include" ]] && nvcc_flags+=("-I${blas_include}")
if [[ -z "$cuda_include" || -z "$blas_include" ]]; then
  warn "CUDA or cuBLAS headers not found (cuda_runtime.h / cublas_v2.h)."
  warn "  Install the CUDA toolkit (e.g. sudo apt install nvidia-cuda-toolkit),"
  warn "  or set NVCC_FLAGS='-I<cuda include> -I<cublas include>'."
  exit 1
fi

# Locate the cuBLAS library for linking (standard layout first, then distro).
lib_dir=""
for d in "${CUDA_HOME:-}/lib64" /usr/local/cuda/lib64 /usr/local/cuda/lib /usr/lib/x86_64-linux-gnu /usr/lib64 /usr/lib; do
  [[ -n "$d" ]] || continue
  if [[ -e "$d/libcublas.so" ]]; then
    lib_dir="$d"
    break
  fi
done
link_flags=()
if [[ -n "$lib_dir" ]]; then
  link_flags+=("-L${lib_dir}")
  # Only embed an rpath for non-standard locations. In particular, do NOT put
  # the system multiarch dir on LD_LIBRARY_PATH at run time: on WSL2 it also
  # contains the native libcuda.so.1, which shadows the WSL libcuda stub in
  # /usr/lib/wsl/lib and makes CUDA report "no CUDA-capable device".
  case "$lib_dir" in
    /usr/lib/x86_64-linux-gnu|/lib/x86_64-linux-gnu|/usr/lib64|/lib64|/usr/lib|/lib) ;;
    *) link_flags+=("-Xlinker" "-rpath" "-Xlinker" "$lib_dir") ;;
  esac
fi

src="$(mktemp "${TMPDIR:-/tmp}/vecmat.XXXXXX.cu")"
bin="${src%.cu}"
err="${src}.err"
cleanup() { rm -f "$src" "$bin" "$err"; }
trap cleanup EXIT

cat >"$src" <<'CUEOF'
#include <cuda_runtime.h>
#include <cublas_v2.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <ctime>

static double now_sec(void) {
  timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

/* "N" -> NxNxN, or "MxNxK". */
static int parse_shape(const char *s, int *m, int *n, int *k) {
  int a = 0, b = 0, c = 0;
  if (std::sscanf(s, "%dx%dx%d", &a, &b, &c) == 3 && a > 0 && b > 0 && c > 0) {
    *m = a; *n = b; *k = c;
    return 1;
  }
  if (std::sscanf(s, "%d", &a) == 1 && a > 0) {
    *m = *n = *k = a;
    return 1;
  }
  return 0;
}

/* Run one MxNxK GEMM and return TFLOPS/TOPS (best of iters), or -1 on failure. */
static double run_gemm(cublasHandle_t h, int M, int N, int K, int iters,
                       cudaDataType ab, cudaDataType cd, cublasComputeType_t comp) {
  size_t ab_esz = (ab == CUDA_R_32F) ? 4 : ((ab == CUDA_R_8I) ? 1 : 2);
  size_t cd_esz = (cd == CUDA_R_32F || cd == CUDA_R_32I) ? 4 : 2;
  size_t a_bytes = (size_t)M * K * ab_esz;
  size_t b_bytes = (size_t)K * N * ab_esz;
  size_t c_bytes = (size_t)M * N * cd_esz;

  void *A = NULL, *B = NULL, *C = NULL;
  if (cudaMalloc(&A, a_bytes) != cudaSuccess || cudaMalloc(&B, b_bytes) != cudaSuccess ||
      cudaMalloc(&C, c_bytes) != cudaSuccess) {
    if (A) cudaFree(A);
    if (B) cudaFree(B);
    if (C) cudaFree(C);
    (void)cudaGetLastError();
    return -1.0;
  }
  cudaMemset(A, 0, a_bytes);
  cudaMemset(B, 0, b_bytes);
  cudaMemset(C, 0, c_bytes);

  float alpha_f = 1.0f, beta_f = 0.0f;
  int32_t alpha_i = 1, beta_i = 0;
  const void *alpha = (comp == CUBLAS_COMPUTE_32I) ? (const void *)&alpha_i : (const void *)&alpha_f;
  const void *beta = (comp == CUBLAS_COMPUTE_32I) ? (const void *)&beta_i : (const void *)&beta_f;

  /* column-major: A is MxK (lda=M), B is KxN (ldb=K), C is MxN (ldc=M) */
  cublasStatus_t st = cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N,
      M, N, K, alpha, A, ab, M, B, ab, K, beta, C, cd, M,
      comp, CUBLAS_GEMM_DEFAULT_TENSOR_OP);
  if (st != CUBLAS_STATUS_SUCCESS) {
    cudaFree(A); cudaFree(B); cudaFree(C);
    (void)cudaGetLastError();
    return -1.0;
  }
  cudaDeviceSynchronize();

  double best = 1e30;
  for (int i = 0; i < iters; i++) {
    double t0 = now_sec();
    cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N,
        M, N, K, alpha, A, ab, M, B, ab, K, beta, C, cd, M,
        comp, CUBLAS_GEMM_DEFAULT_TENSOR_OP);
    cudaDeviceSynchronize();
    double t1 = now_sec();
    if (t1 - t0 < best) best = t1 - t0;
  }

  cudaFree(A); cudaFree(B); cudaFree(C);
  return 2.0 * (double)M * N * K / best / 1e12;
}

struct shape {
  int m, n, k;
  char name[24];
};

int main(int argc, char **argv) {
  int iters = 5;
  if (argc > 1) iters = atoi(argv[1]);
  if (iters < 1) iters = 1;

  shape shapes[32];
  int nshapes = 0;
  for (int ai = 2; ai < argc && nshapes < 32; ai++) {
    int m, n, k;
    if (!parse_shape(argv[ai], &m, &n, &k)) continue;
    shapes[nshapes].m = m;
    shapes[nshapes].n = n;
    shapes[nshapes].k = k;
    snprintf(shapes[nshapes].name, sizeof(shapes[nshapes].name), "%dx%dx%d", m, n, k);
    nshapes++;
  }
  if (nshapes == 0) {
    static const char *def[] = {
      "128", "256", "512", "1024", "2048", "4096", "8192",
      "8192x128x8192", "128x8192x8192", "8192x8192x128"
    };
    for (size_t i = 0; i < sizeof(def) / sizeof(def[0]) && nshapes < 32; i++) {
      int m, n, k;
      if (!parse_shape(def[i], &m, &n, &k)) continue;
      shapes[nshapes].m = m;
      shapes[nshapes].n = n;
      shapes[nshapes].k = k;
      snprintf(shapes[nshapes].name, sizeof(shapes[nshapes].name), "%dx%dx%d", m, n, k);
      nshapes++;
    }
  }

  cudaDeviceProp prop;
  if (cudaGetDeviceProperties(&prop, 0) == cudaSuccess) {
    /* Keep the "device: <name> (<target>), <n> CUs" shape used by the
       rocBLAS tester so test_compare.py can parse both. */
    printf("device: %s (sm_%d%d), %d CUs\n", prop.name, prop.major, prop.minor,
           prop.multiProcessorCount);
  }

  cublasHandle_t h;
  if (cublasCreate(&h) != CUBLAS_STATUS_SUCCESS) {
    printf("cublasCreate failed\n");
    return 1;
  }

  double f32v[32], f16v[32], bf16v[32], i8v[32];
  for (int i = 0; i < nshapes; i++) {
    fprintf(stderr, "running GEMM %s ...\n", shapes[i].name);
    f32v[i] = run_gemm(h, shapes[i].m, shapes[i].n, shapes[i].k, iters, CUDA_R_32F, CUDA_R_32F, CUBLAS_COMPUTE_32F);
    f16v[i] = run_gemm(h, shapes[i].m, shapes[i].n, shapes[i].k, iters, CUDA_R_16F, CUDA_R_32F, CUBLAS_COMPUTE_32F);
    bf16v[i] = run_gemm(h, shapes[i].m, shapes[i].n, shapes[i].k, iters, CUDA_R_16BF, CUDA_R_32F, CUBLAS_COMPUTE_32F);
    i8v[i] = run_gemm(h, shapes[i].m, shapes[i].n, shapes[i].k, iters, CUDA_R_8I, CUDA_R_32I, CUBLAS_COMPUTE_32I);
  }
  cublasDestroy(h);

  char c_shape[32][24], c32[32][16], c16[32][16], cbf[32][16], ci8[32][16];
  char r16[32][16], rbf[32][16], ri8[32][16];
  int w_shape = 5, w32 = 6, w16 = 6, wbf = 6, wi8 = 6, wr16 = 9, wrbf = 9, wri8 = 9;
  for (int i = 0; i < nshapes; i++) {
    snprintf(c_shape[i], sizeof(c_shape[i]), "%s", shapes[i].name);
    if (f32v[i] > 0) snprintf(c32[i], sizeof(c32[i]), "%.2f", f32v[i]); else snprintf(c32[i], sizeof(c32[i]), "-");
    if (f16v[i] > 0) snprintf(c16[i], sizeof(c16[i]), "%.2f", f16v[i]); else snprintf(c16[i], sizeof(c16[i]), "-");
    if (bf16v[i] > 0) snprintf(cbf[i], sizeof(cbf[i]), "%.2f", bf16v[i]); else snprintf(cbf[i], sizeof(cbf[i]), "-");
    if (i8v[i] > 0) snprintf(ci8[i], sizeof(ci8[i]), "%.2f", i8v[i]); else snprintf(ci8[i], sizeof(ci8[i]), "-");
    if (f32v[i] > 0 && f16v[i] > 0) snprintf(r16[i], sizeof(r16[i]), "%+.0f%%", (f16v[i] / f32v[i] - 1.0) * 100.0); else snprintf(r16[i], sizeof(r16[i]), "-");
    if (f32v[i] > 0 && bf16v[i] > 0) snprintf(rbf[i], sizeof(rbf[i]), "%+.0f%%", (bf16v[i] / f32v[i] - 1.0) * 100.0); else snprintf(rbf[i], sizeof(rbf[i]), "-");
    if (f32v[i] > 0 && i8v[i] > 0) snprintf(ri8[i], sizeof(ri8[i]), "%+.0f%%", (i8v[i] / f32v[i] - 1.0) * 100.0); else snprintf(ri8[i], sizeof(ri8[i]), "-");

    int l;
    l = (int)strlen(c_shape[i]); if (l > w_shape) w_shape = l;
    l = (int)strlen(c32[i]); if (l > w32) w32 = l;
    l = (int)strlen(c16[i]); if (l > w16) w16 = l;
    l = (int)strlen(cbf[i]); if (l > wbf) wbf = l;
    l = (int)strlen(ci8[i]); if (l > wi8) wi8 = l;
    l = (int)strlen(r16[i]); if (l > wr16) wr16 = l;
    l = (int)strlen(rbf[i]); if (l > wrbf) wrbf = l;
    l = (int)strlen(ri8[i]); if (l > wri8) wri8 = l;
  }

  printf("\ncuBLAS GEMM sweep (best of %d; fp32 = vector, fp16/bf16/int8 = tensor core path;\n", iters);
  printf("int8 figures are TOPS):\n");
  printf("  %-*s  %*s  %*s  %*s  %*s  %*s  %*s  %*s\n", w_shape, "shape", w32, "fp32", w16, "fp16",
         wbf, "bf16", wi8, "int8", wr16, "fp16/fp32", wrbf, "bf16/fp32", wri8, "int8/fp32");
  for (int i = 0; i < nshapes; i++) {
    printf("  %-*s  %*s  %*s  %*s  %*s  %*s  %*s  %*s\n", w_shape, c_shape[i], w32, c32[i], w16, c16[i],
           wbf, cbf[i], wi8, ci8[i], wr16, r16[i], wrbf, rbf[i], wri8, ri8[i]);
  }

  double sum16 = 0, sumbf = 0, sumi8 = 0;
  int cnt = 0, cnt8 = 0;
  for (int i = 0; i < nshapes; i++) {
    if (f32v[i] > 0 && f16v[i] > 0) {
      sum16 += f16v[i] / f32v[i];
      sumbf += (bf16v[i] > 0 ? bf16v[i] / f32v[i] : 1.0);
      cnt++;
    }
    if (f32v[i] > 0 && i8v[i] > 0) { sumi8 += i8v[i] / f32v[i]; cnt8++; }
  }
  printf("\nTakeaways:\n");
  if (cnt > 0) {
    printf("  - tensor core vs vector path (average over shapes): fp16 %+.0f%%, bf16 %+.0f%%\n",
           (sum16 / cnt - 1.0) * 100.0, (sumbf / cnt - 1.0) * 100.0);
  }
  if (cnt8 > 0) {
    printf("  - int8 vs fp32 vector path (average over shapes): %+.0f%%\n", (sumi8 / cnt8 - 1.0) * 100.0);
  } else {
    printf("  - int8 GEMM not available on this GPU/cuBLAS build\n");
  }
  if (cnt > 0 && sum16 / cnt > 1.0)
    printf("  - tensor cores (matrix path) outperform the fp32 vector path on this GPU\n");
  else if (cnt > 0)
    printf("  - no matrix-path advantage measured (vector path is at least as fast)\n");
  printf("  - small shapes are launch/occupancy bound; large shapes approach memory-bandwidth limits\n");
  return 0;
}
CUEOF

log "Compiling vector vs matrix GEMM sweep..."
if ! "$nvcc_bin" "${nvcc_flags[@]}" -O3 -o "$bin" "$src" "${link_flags[@]}" -lcublas 2>"$err"; then
  warn "Could not compile the GEMM sweep:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Running vector vs matrix GEMM sweep (best of ${gemm_iters})..."
rc=0
# cuBLAS links against the unversioned libcuda.so, which on WSL2 resolves to the
# native driver in /lib/x86_64-linux-gnu instead of the WSL stub in
# /usr/lib/wsl/lib. Put the WSL dir first so the GPU is actually visible.
if [[ -e /usr/lib/wsl/lib/libcuda.so.1 ]]; then
  LD_LIBRARY_PATH="/usr/lib/wsl/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$bin" "$gemm_iters" "${gemm_sizes[@]}" || rc=$?
else
  "$bin" "$gemm_iters" "${gemm_sizes[@]}" || rc=$?
fi
if [[ "$rc" -ne 0 ]]; then
  warn "GEMM sweep exited with rc=$rc"
fi
exit "$rc"
