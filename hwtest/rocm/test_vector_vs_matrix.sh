#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Vector (VALU) vs matrix (WMMA) compute sweep for AMD GPUs, using rocBLAS GEMM.
# - fp32 exercises the vector FMA path
# - fp16/bf16 use the matrix (WMMA) instructions on RDNA3; note RDNA3 has no
#   MFMA/systolic array like CDNA, so WMMA is the closest "systolic" path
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
#   HIPCC       HIP compiler (default hipcc)
#   HIPCC_FLAGS extra flags for hipcc (e.g. include dirs)
#
# Requires: hipcc, HIP headers and rocBLAS headers (ROCm development packages).

warn() { printf '\n[WARN] %s\n' "$*" >&2; }
log()  { printf '\n==> %s\n' "$*"; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

quick=0
case "${1:-}" in
  --quick) quick=1 ;;
  "") ;;
  *) warn "Unknown argument '$1' (ignoring; use --quick for a fast run)" ;;
esac

hipcc_bin="${HIPCC:-hipcc}"
if ! have_cmd "$hipcc_bin"; then
  warn "HIP compiler '$hipcc_bin' not found (install ROCm development packages)."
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

hipcc_flags=()
if [[ -n "${HIPCC_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  hipcc_flags=(${HIPCC_FLAGS})
fi

# Locate HIP and rocBLAS headers (standard ROCm layout first).
hip_include=""
blas_include=""
for d in /opt/rocm/include /opt/rocm/*/include /usr/local/include /usr/include; do
  [[ -z "$hip_include" && -e "$d/hip/hip_runtime.h" ]] && hip_include="$d"
  [[ -z "$blas_include" && -e "$d/rocblas/rocblas.h" ]] && blas_include="$d"
done
# Last resort: headers unpacked outside /opt/rocm (e.g. extracted from packages).
[[ -z "$hip_include" && -e /tmp/hipdev/opt/rocm/core-10.2/include/hip/hip_runtime.h ]] && hip_include=/tmp/hipdev/opt/rocm/core-10.2/include
[[ -z "$blas_include" && -e /tmp/blasdev/opt/rocm/core-10.2/include/rocblas/rocblas.h ]] && blas_include=/tmp/blasdev/opt/rocm/core-10.2/include
[[ -n "$hip_include" ]] && hipcc_flags+=("-I${hip_include}")
[[ -n "$blas_include" ]] && hipcc_flags+=("-I${blas_include}")
if [[ -z "$hip_include" || -z "$blas_include" ]]; then
  warn "HIP or rocBLAS headers not found."
  warn "  Install the ROCm development packages (e.g. amdrocm-runtime-dev amdrocm-blas-dev),"
  warn "  or set HIPCC_FLAGS='-I<hip include> -I<rocblas include>'."
  exit 1
fi

# Locate the rocBLAS library for linking.
lib_dir=""
for d in /opt/rocm/lib /opt/rocm/*/lib; do
  if [[ -e "$d/librocblas.so" ]]; then
    lib_dir="$d"
    break
  fi
done
lib_flags=()
[[ -n "$lib_dir" ]] && lib_flags=("-L${lib_dir}")

src="$(mktemp "${TMPDIR:-/tmp}/vecmat.XXXXXX.cpp")"
bin="${src%.cpp}"
err="${src}.err"
cleanup() { rm -f "$src" "$bin" "$err"; }
trap cleanup EXIT

cat >"$src" <<'CEOF'
#include <hip/hip_runtime.h>
#include <rocblas/rocblas.h>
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
static double run_gemm(rocblas_handle h, int M, int N, int K, int iters,
                       rocblas_datatype ab, rocblas_datatype cd, rocblas_datatype comp) {
  size_t ab_esz = (ab == rocblas_datatype_f32_r) ? 4 : ((ab == rocblas_datatype_i8_r) ? 1 : 2);
  size_t cd_esz = (cd == rocblas_datatype_f32_r || cd == rocblas_datatype_i32_r) ? 4 : 2;
  size_t a_bytes = (size_t)M * K * ab_esz;
  size_t b_bytes = (size_t)K * N * ab_esz;
  size_t c_bytes = (size_t)M * N * cd_esz;

  void *A = NULL, *B = NULL, *C = NULL, *D = NULL;
  if (hipMalloc(&A, a_bytes) != hipSuccess || hipMalloc(&B, b_bytes) != hipSuccess ||
      hipMalloc(&C, c_bytes) != hipSuccess || hipMalloc(&D, c_bytes) != hipSuccess) {
    if (A) hipFree(A);
    if (B) hipFree(B);
    if (C) hipFree(C);
    if (D) hipFree(D);
    return -1.0;
  }
  hipMemset(A, 0, a_bytes);
  hipMemset(B, 0, b_bytes);
  hipMemset(C, 0, c_bytes);
  hipMemset(D, 0, c_bytes);

  float alpha_f = 1.0f, beta_f = 0.0f;
  int32_t alpha_i = 1, beta_i = 0;
  const void *alpha = (comp == rocblas_datatype_i32_r) ? (const void *)&alpha_i : (const void *)&alpha_f;
  const void *beta = (comp == rocblas_datatype_i32_r) ? (const void *)&beta_i : (const void *)&beta_f;

  /* row-major: A is MxK (lda=K), B is KxN (ldb=N), C/D are MxN (ldc=N) */
  rocblas_status st = rocblas_gemm_ex(h, rocblas_operation_none, rocblas_operation_none,
      M, N, K, alpha, A, ab, M, B, ab, K, beta, C, cd, M, D, cd, M, comp,
      rocblas_gemm_algo_standard, 0, 0);
  if (st != rocblas_status_success) {
    hipFree(A); hipFree(B); hipFree(C); hipFree(D);
    return -1.0;
  }
  hipDeviceSynchronize();

  double best = 1e30;
  for (int i = 0; i < iters; i++) {
    double t0 = now_sec();
    rocblas_gemm_ex(h, rocblas_operation_none, rocblas_operation_none,
        M, N, K, alpha, A, ab, M, B, ab, K, beta, C, cd, M, D, cd, M, comp,
        rocblas_gemm_algo_standard, 0, 0);
    hipDeviceSynchronize();
    double t1 = now_sec();
    if (t1 - t0 < best) best = t1 - t0;
  }

  hipFree(A); hipFree(B); hipFree(C); hipFree(D);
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

  hipDeviceProp_t prop;
  if (hipGetDeviceProperties(&prop, 0) == hipSuccess) {
    printf("device: %s (%s), %d CUs\n", prop.name, prop.gcnArchName, prop.multiProcessorCount);
  }

  rocblas_handle h;
  if (rocblas_create_handle(&h) != rocblas_status_success) {
    printf("rocblas_create_handle failed\n");
    return 1;
  }

  double f32v[32], f16v[32], bf16v[32], i8v[32];
  for (int i = 0; i < nshapes; i++) {
    fprintf(stderr, "running GEMM %s ...\n", shapes[i].name);
    f32v[i] = run_gemm(h, shapes[i].m, shapes[i].n, shapes[i].k, iters, rocblas_datatype_f32_r, rocblas_datatype_f32_r, rocblas_datatype_f32_r);
    f16v[i] = run_gemm(h, shapes[i].m, shapes[i].n, shapes[i].k, iters, rocblas_datatype_f16_r, rocblas_datatype_f32_r, rocblas_datatype_f32_r);
    bf16v[i] = run_gemm(h, shapes[i].m, shapes[i].n, shapes[i].k, iters, rocblas_datatype_bf16_r, rocblas_datatype_f32_r, rocblas_datatype_f32_r);
    i8v[i] = run_gemm(h, shapes[i].m, shapes[i].n, shapes[i].k, iters, rocblas_datatype_i8_r, rocblas_datatype_i32_r, rocblas_datatype_i32_r);
  }
  rocblas_destroy_handle(h);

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

  printf("\nrocBLAS GEMM sweep (best of %d; fp32 = vector, fp16/bf16/int8 = matrix path;\n", iters);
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
    printf("  - matrix vs vector path (average over shapes): fp16 %+.0f%%, bf16 %+.0f%%\n",
           (sum16 / cnt - 1.0) * 100.0, (sumbf / cnt - 1.0) * 100.0);
  }
  if (cnt8 > 0) {
    printf("  - int8 vs fp32 vector path (average over shapes): %+.0f%%\n", (sumi8 / cnt8 - 1.0) * 100.0);
  } else {
    printf("  - int8 GEMM not available on this GPU/rocBLAS build\n");
  }
  if (cnt > 0 && sum16 / cnt > 1.0)
    printf("  - WMMA (matrix) instructions outperform the fp32 vector path on this GPU\n");
  else if (cnt > 0)
    printf("  - no matrix-path advantage measured (vector path is at least as fast)\n");
  printf("  - small shapes are launch/occupancy bound; large shapes approach memory-bandwidth limits\n");
  return 0;
}
CEOF

log "Compiling vector vs matrix GEMM sweep..."
if ! "$hipcc_bin" "${hipcc_flags[@]}" -O3 -o "$bin" "$src" "${lib_flags[@]}" -lrocblas 2>"$err"; then
  warn "Could not compile the GEMM sweep:"
  sed -n '1,15p' "$err" | sed 's/^/  /'
  exit 1
fi

log "Running vector vs matrix GEMM sweep (best of ${gemm_iters})..."
rc=0
LD_LIBRARY_PATH="${lib_dir:+$lib_dir:}${LD_LIBRARY_PATH:-}" "$bin" "$gemm_iters" "${gemm_sizes[@]}" || rc=$?
if [[ "$rc" -ne 0 ]]; then
  warn "GEMM sweep exited with rc=$rc"
fi
exit "$rc"
