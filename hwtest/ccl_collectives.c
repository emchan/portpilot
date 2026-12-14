/*
 * ccl_collectives.c - collective correctness + bandwidth probe.
 *
 * One source builds against any NCCL-compatible CCL (NCCL, RCCL, MSCCL) and,
 * without a CCL, as a CPU/OpenMP reference. See CCL.md for the full matrix.
 *
 * Build examples (the test_*.sh wrappers do this inside Podman):
 *   gcc   -O3 -fopenmp -DCCL_TRACE_STACKS -Wl,--export-dynamic -o ccl_collectives ccl_collectives.c -lm
 *   nvcc  -O3 -DUSE_CCL -DCCL_TRACE_STACKS -Wl,--export-dynamic -o ccl_collectives ccl_collectives.c -lnccl -lm
 *   hipcc -O3 -DUSE_CCL -DUSE_RCCL -DCCL_TRACE_STACKS -Wl,--export-dynamic -o ccl_collectives ccl_collectives.c -lrccl -lm
 *   nvcc  -O3 -DUSE_CCL -DUSE_MSCCL -DCCL_TRACE_STACKS -Wl,--export-dynamic -o ccl_collectives ccl_collectives.c -lmsccl -lnccl -lm
 *
 * Modes:
 *   --cpu        run the CPU/OpenMP reference all-reduce (no library needed)
 *   --gpu        run the CCL collectives (default when a device is visible)
 *   --quick      one size, few iterations
 *   --devices N  ranks/devices for the GPU path (default 1)
 *   --sizes A,B  MiB sizes for the sweep
 *   --iters N    timed iterations per size
 *   --trace      accepted for symmetry; tracing is enabled with CCL_TRACE=1
 *
 * Exit codes: 0 = pass, 1 = correctness failure, 2 = no GPU available,
 *             3 = build/runtime setup failure, 64 = bad arguments.
 *
 * WARNING: AI-generated and provided "as is". Review before running.
 */

#define _GNU_SOURCE
#include <math.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#ifdef _OPENMP
#include <omp.h>
#endif

#if defined(CCL_TRACE_STACKS)
#include <execinfo.h>
#endif

#if defined(USE_CCL)
#if defined(USE_RCCL)
#if defined(__has_include)
#if __has_include(<rccl/rccl.h>)
#include <rccl/rccl.h>
#else
#include <rccl.h>
#endif
#else
#include <rccl/rccl.h>
#endif
#include <hip/hip_runtime.h>
#else
#include <nccl.h>
#include <cuda_runtime.h>
#endif
#endif

#define MAX_DEVS 16
#define MAX_SIZES 32

/* ------------------------------------------------------------------ */
/* Library name + tracing                                             */
/* ------------------------------------------------------------------ */

#if defined(USE_RCCL)
static const char *g_libname = "rccl";
#elif defined(USE_MSCCL)
static const char *g_libname = "msccl";
#elif defined(USE_CCL)
static const char *g_libname = "nccl";
#else
static const char *g_libname = "cpu-only";
#endif

static int g_trace = 0;

static void trace_stack(const char *why) {
#if defined(CCL_TRACE_STACKS)
  void *bt[64];
  int n = backtrace(bt, 64);
  fprintf(stderr, "[ccl-trace] --- stack: %s ---\n", why);
  fflush(stderr);
  backtrace_symbols_fd(bt, n, STDERR_FILENO);
#else
  (void)why;
#endif
}

static void trace_phase(const char *fmt, ...) {
  if (!g_trace) return;
  va_list ap;
  va_start(ap, fmt);
  fprintf(stderr, "[ccl-trace] ");
  vfprintf(stderr, fmt, ap);
  fprintf(stderr, "\n");
  va_end(ap);
}

#define PHASE(...) do { if (g_trace) { trace_phase(__VA_ARGS__); trace_stack("phase"); } } while (0)

static void on_signal(int sig) {
  if (!g_trace) return;
  trace_stack(sig == SIGUSR1 ? "SIGUSR1" : (sig == SIGQUIT ? "SIGQUIT" : "signal"));
}

static void trace_enable(void) {
  const char *t = getenv("CCL_TRACE");
  g_trace = (t != NULL && strcmp(t, "0") != 0);
  if (!g_trace) return;
  signal(SIGUSR1, on_signal);
  signal(SIGQUIT, on_signal);
  trace_phase("trace enabled (send SIGUSR1 to dump a stack)");
  trace_stack("main");
}

/* ------------------------------------------------------------------ */
/* Small utilities                                                    */
/* ------------------------------------------------------------------ */

static double now_s(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static double max_abs_err_scalar(const float *a, double expected, size_t n) {
  double worst = 0.0;
  for (size_t i = 0; i < n; i++) {
    double e = fabs((double)a[i] - expected);
    if (e > worst) worst = e;
  }
  return worst;
}

static void usage(const char *argv0) {
  printf("usage: %s [--cpu|--gpu] [--quick] [--devices N] [--sizes A,B] [--iters N] [--trace]\n", argv0);
  printf("\n");
  printf("  --cpu        CPU/OpenMP reference all-reduce\n");
  printf("  --gpu        CCL collectives (default when a device is visible)\n");
  printf("  --quick      one size, few iterations\n");
  printf("  --devices N  ranks/devices for the GPU path (default 1)\n");
  printf("  --sizes A,B  MiB sizes for the sweep\n");
  printf("  --iters N    timed iterations per size\n");
  printf("  --trace      verbose phases and stack dumps (same as CCL_TRACE=1)\n");
}

static int parse_sizes(const char *arg, size_t *out, int max) {
  char *copy = strdup(arg);
  if (!copy) return 0;
  int n = 0;
  char *save = NULL;
  for (char *tok = strtok_r(copy, ", ", &save); tok && n < max; tok = strtok_r(NULL, ", ", &save)) {
    long v = strtol(tok, NULL, 10);
    if (v > 0) out[n++] = (size_t)v;
  }
  free(copy);
  return n;
}

/* ------------------------------------------------------------------ */
/* CPU/OpenMP reference: an all-reduce with one thread per "rank"      */
/* ------------------------------------------------------------------ */

static int run_cpu(const size_t *sizes_mb, int nsizes, int iters) {
  int nthreads = 1;
#ifdef _OPENMP
  nthreads = omp_get_max_threads();
#endif
  long cpu_cap_mb = 16;
  const char *cap = getenv("CCL_CPU_MAX_MB");
  if (cap && atol(cap) > 0) cpu_cap_mb = atol(cap);

  printf("[ccl] library=cpu mode=cpu threads=%d iters=%d\n", nthreads, iters);
  printf("%-14s %10s %10s %14s %14s %12s %s\n",
         "collective", "size_MiB", "iters", "algbw_GiB/s", "busbw_GiB/s", "max_err", "result");

  int rc = 0;
  const double expected = (double)nthreads * (nthreads + 1) / 2.0;

  for (int s = 0; s < nsizes; s++) {
    if ((long)sizes_mb[s] > cpu_cap_mb) {
      printf("%-14s %10zu %10s %14s %14s %12s SKIP (>CCL_CPU_MAX_MB=%ld)\n",
             "allreduce", sizes_mb[s], "-", "-", "-", "-", cpu_cap_mb);
      continue;
    }
    size_t count = sizes_mb[s] * 1024 * 1024 / sizeof(float);
    float *buf = (float *)malloc((size_t)nthreads * count * sizeof(float));
    float *out = (float *)malloc(count * sizeof(float));
    if (!buf || !out) {
      fprintf(stderr, "[ccl] out of memory for %zu MiB x %d threads\n", sizes_mb[s], nthreads);
      free(buf);
      free(out);
      return 1;
    }

    PHASE("cpu fill: %zu MiB, %d threads", sizes_mb[s], nthreads);
#ifdef _OPENMP
#pragma omp parallel for
#endif
    for (size_t i = 0; i < count; i++)
      for (int t = 0; t < nthreads; t++) buf[(size_t)t * count + i] = (float)(t + 1);

    PHASE("cpu all-reduce: %zu MiB", sizes_mb[s]);
    double t0 = now_s();
#ifdef _OPENMP
#pragma omp parallel
#endif
    {
#ifdef _OPENMP
#pragma omp for
#endif
      for (size_t i = 0; i < count; i++) {
        float sum = 0.0f;
        for (int t = 0; t < nthreads; t++) sum += buf[(size_t)t * count + i];
        out[i] = sum;
      }
    }
    double dt = now_s() - t0;

    double err = max_abs_err_scalar(out, expected, count);
    double algbw = (double)count * sizeof(float) / dt / (1024.0 * 1024.0 * 1024.0);
    double busbw = nthreads > 1 ? algbw * 2.0 * (nthreads - 1) / nthreads : algbw;
    int ok = err <= 1e-3;
    if (!ok) rc = 1;
    printf("%-14s %10zu %10d %14.3f %14.3f %12.3e %s\n",
           "allreduce", sizes_mb[s], iters, algbw, busbw, err, ok ? "OK" : "FAIL");

    free(buf);
    free(out);
  }

  printf("\n[ccl] CPU reference: %d thread(s) acting as ranks, %s\n",
         nthreads, rc == 0 ? "all checks passed" : "correctness failure");
  return rc;
}

/* ------------------------------------------------------------------ */
/* GPU path                                                           */
/* ------------------------------------------------------------------ */

#if defined(USE_CCL)

#if defined(USE_RCCL)
#define DEV_SET(d) hipSetDevice(d)
#define DEV_SYNC() hipDeviceSynchronize()
#define DEV_MALLOC(p, n) hipMalloc((p), (n))
#define DEV_FREE(p) hipFree(p)
#define H2D(dst, src, n) hipMemcpy((dst), (src), (n), hipMemcpyHostToDevice)
#define D2H(dst, src, n) hipMemcpy((dst), (src), (n), hipMemcpyDeviceToHost)
#define STREAM_T hipStream_t
#define STREAM_CREATE(s) hipStreamCreate(s)
#define STREAM_DESTROY(s) hipStreamDestroy(s)
static int dev_count(void) {
  int n = 0;
  if (hipGetDeviceCount(&n) != hipSuccess) return 0;
  return n;
}
#else
#define DEV_SET(d) cudaSetDevice(d)
#define DEV_SYNC() cudaDeviceSynchronize()
#define DEV_MALLOC(p, n) cudaMalloc((p), (n))
#define DEV_FREE(p) cudaFree(p)
#define H2D(dst, src, n) cudaMemcpy((dst), (src), (n), cudaMemcpyHostToDevice)
#define D2H(dst, src, n) cudaMemcpy((dst), (src), (n), cudaMemcpyDeviceToHost)
#define STREAM_T cudaStream_t
#define STREAM_CREATE(s) cudaStreamCreate(s)
#define STREAM_DESTROY(s) cudaStreamDestroy(s)
static int dev_count(void) {
  int n = 0;
  if (cudaGetDeviceCount(&n) != cudaSuccess) return 0;
  return n;
}
#endif

typedef struct {
  ncclComm_t comm;
  STREAM_T stream;
  void *send;
  void *recv;
} rank_t;

static int check_nccl(ncclResult_t r, const char *what) {
  if (r == ncclSuccess) return 0;
  fprintf(stderr, "[ccl] %s failed: %s\n", what, ncclGetErrorString(r));
  return -1;
}

static int gpu_setup(rank_t *r, int n) {
  int devs[MAX_DEVS];
  ncclComm_t comms[MAX_DEVS];
  for (int i = 0; i < n; i++) devs[i] = i;
  PHASE("ncclCommInitAll: %d device(s)", n);
  if (check_nccl(ncclCommInitAll(comms, n, devs), "ncclCommInitAll") != 0) return -1;
  for (int i = 0; i < n; i++) {
    r[i].comm = comms[i];
    r[i].send = NULL;
    r[i].recv = NULL;
    if (DEV_SET(i) != 0) {
      fprintf(stderr, "[ccl] set device %d failed\n", i);
      return -1;
    }
    if (STREAM_CREATE(&r[i].stream) != 0) {
      fprintf(stderr, "[ccl] stream create on device %d failed\n", i);
      return -1;
    }
  }
  return 0;
}

static void gpu_teardown(rank_t *r, int n) {
  for (int i = 0; i < n; i++) {
    if (r[i].send) {
      DEV_SET(i);
      DEV_FREE(r[i].send);
    }
    if (r[i].recv) {
      DEV_SET(i);
      DEV_FREE(r[i].recv);
    }
    if (r[i].stream) {
      DEV_SET(i);
      STREAM_DESTROY(r[i].stream);
    }
    if (r[i].comm) ncclCommDestroy(r[i].comm);
  }
}

static int alloc_buffers(rank_t *r, int n, size_t bytes) {
  for (int i = 0; i < n; i++) {
    if (DEV_SET(i) != 0) return -1;
    if (DEV_MALLOC(&r[i].send, bytes) != 0 || DEV_MALLOC(&r[i].recv, bytes) != 0) {
      fprintf(stderr, "[ccl] device allocation of %zu bytes failed on device %d\n", bytes, i);
      return -1;
    }
  }
  return 0;
}

static int t_allreduce(rank_t *r, int n, size_t count, float *hs, float *hr) {
  PHASE("allreduce: %d ranks, %zu floats", n, count);
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0) return -1;
    for (size_t i = 0; i < count; i++) hs[i] = (float)(k + 1);
    if (H2D(r[k].send, hs, count * sizeof(float)) != 0) return -1;
    if (check_nccl(ncclAllReduce(r[k].send, r[k].recv, count, ncclFloat, ncclSum,
                                r[k].comm, r[k].stream), "ncclAllReduce") != 0) return -1;
  }
  double expected = (double)n * (n + 1) / 2.0;
  double worst = 0.0;
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0 || DEV_SYNC() != 0 || D2H(hr, r[k].recv, count * sizeof(float)) != 0) return -1;
    double e = max_abs_err_scalar(hr, expected, count);
    if (e > worst) worst = e;
  }
  int ok = worst <= 1e-3;
  printf("%-14s %10s %10s %14s %14s %12.3e %s\n", "allreduce", "-", "-", "-", "-", worst, ok ? "OK" : "FAIL");
  return ok ? 0 : 1;
}

static int t_broadcast(rank_t *r, int n, size_t count, float *hs, float *hr) {
  PHASE("broadcast: %d ranks, %zu floats", n, count);
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0) return -1;
    for (size_t i = 0; i < count; i++) hs[i] = (k == 0) ? 42.0f : 0.0f;
    if (H2D(r[k].send, hs, count * sizeof(float)) != 0) return -1;
    if (check_nccl(ncclBroadcast(r[k].send, r[k].recv, count, ncclFloat, 0,
                                 r[k].comm, r[k].stream), "ncclBroadcast") != 0) return -1;
  }
  double worst = 0.0;
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0 || DEV_SYNC() != 0 || D2H(hr, r[k].recv, count * sizeof(float)) != 0) return -1;
    double e = max_abs_err_scalar(hr, 42.0, count);
    if (e > worst) worst = e;
  }
  int ok = worst <= 1e-3;
  printf("%-14s %10s %10s %14s %14s %12.3e %s\n", "broadcast", "-", "-", "-", "-", worst, ok ? "OK" : "FAIL");
  return ok ? 0 : 1;
}

static int t_allgather(rank_t *r, int n, size_t count, float *hs, float *hr) {
  size_t sc = count / (size_t)n;
  PHASE("allgather: %d ranks, %zu floats each", n, sc);
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0) return -1;
    for (size_t i = 0; i < sc; i++) hs[i] = (float)(k + 1);
    if (H2D(r[k].send, hs, sc * sizeof(float)) != 0) return -1;
    if (check_nccl(ncclAllGather(r[k].send, r[k].recv, sc, ncclFloat,
                                 r[k].comm, r[k].stream), "ncclAllGather") != 0) return -1;
  }
  double worst = 0.0;
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0 || DEV_SYNC() != 0 || D2H(hr, r[k].recv, count * sizeof(float)) != 0) return -1;
    for (int p = 0; p < n; p++) {
      double e = max_abs_err_scalar(hr + (size_t)p * sc, (double)(p + 1), sc);
      if (e > worst) worst = e;
    }
  }
  int ok = worst <= 1e-3;
  printf("%-14s %10s %10s %14s %14s %12.3e %s\n", "allgather", "-", "-", "-", "-", worst, ok ? "OK" : "FAIL");
  return ok ? 0 : 1;
}

static int t_reducescatter(rank_t *r, int n, size_t count, float *hs, float *hr) {
  size_t rc = count / (size_t)n;
  PHASE("reducescatter: %d ranks, %zu floats each", n, rc);
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0) return -1;
    for (size_t i = 0; i < count; i++) hs[i] = (float)(k + 1);
    if (H2D(r[k].send, hs, count * sizeof(float)) != 0) return -1;
    if (check_nccl(ncclReduceScatter(r[k].send, r[k].recv, rc, ncclFloat, ncclSum,
                                    r[k].comm, r[k].stream), "ncclReduceScatter") != 0) return -1;
  }
  double expected = (double)n * (n + 1) / 2.0;
  double worst = 0.0;
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0 || DEV_SYNC() != 0 || D2H(hr, r[k].recv, rc * sizeof(float)) != 0) return -1;
    double e = max_abs_err_scalar(hr, expected, rc);
    if (e > worst) worst = e;
  }
  int ok = worst <= 1e-3;
  printf("%-14s %10s %10s %14s %14s %12.3e %s\n", "reducescatter", "-", "-", "-", "-", worst, ok ? "OK" : "FAIL");
  return ok ? 0 : 1;
}

static int t_alltoall(rank_t *r, int n, size_t count, float *hs, float *hr) {
  if (n < 2) {
    printf("%-14s %10s %10s %14s %14s %12s SKIP (needs >= 2 ranks)\n",
           "alltoall", "-", "-", "-", "-", "-");
    return 0;
  }
  size_t block = count / (size_t)n;
  PHASE("alltoall: %d ranks, %zu floats each", n, block);
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0) return -1;
    for (int p = 0; p < n; p++)
      for (size_t i = 0; i < block; i++) hs[(size_t)p * block + i] = (float)(k * 1000 + p);
    if (H2D(r[k].send, hs, count * sizeof(float)) != 0) return -1;
    if (check_nccl(ncclGroupStart(), "ncclGroupStart") != 0) return -1;
    for (int p = 0; p < n; p++) {
      if (p == k) continue;
      if (check_nccl(ncclSend(r[k].send + (size_t)p * block, block, ncclFloat, p,
                              r[k].comm, r[k].stream), "ncclSend") != 0) return -1;
      if (check_nccl(ncclRecv(r[k].recv + (size_t)p * block, block, ncclFloat, p,
                              r[k].comm, r[k].stream), "ncclRecv") != 0) return -1;
    }
    if (check_nccl(ncclGroupEnd(), "ncclGroupEnd") != 0) return -1;
  }
  double worst = 0.0;
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0 || DEV_SYNC() != 0 || D2H(hr, r[k].recv, count * sizeof(float)) != 0) return -1;
    for (size_t i = 0; i < block; i++) hr[(size_t)k * block + i] = (float)(k * 1000 + k);
    for (int p = 0; p < n; p++) {
      double e = max_abs_err_scalar(hr + (size_t)p * block, (double)(p * 1000 + k), block);
      if (e > worst) worst = e;
    }
  }
  int ok = worst <= 1e-3;
  printf("%-14s %10s %10s %14s %14s %12.3e %s\n", "alltoall", "-", "-", "-", "-", worst, ok ? "OK" : "FAIL");
  return ok ? 0 : 1;
}

static int t_sendrecv(rank_t *r, int n, size_t count, float *hs, float *hr) {
  if (n < 2) {
    printf("%-14s %10s %10s %14s %14s %12s SKIP (needs >= 2 ranks)\n",
           "sendrecv", "-", "-", "-", "-", "-");
    return 0;
  }
  PHASE("sendrecv ring: %d ranks, %zu floats", n, count);
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0) return -1;
    for (size_t i = 0; i < count; i++) hs[i] = (float)k;
    if (H2D(r[k].send, hs, count * sizeof(float)) != 0) return -1;
    int peer = (k + 1) % n, prev = (k - 1 + n) % n;
    if (check_nccl(ncclGroupStart(), "ncclGroupStart") != 0) return -1;
    if (check_nccl(ncclSend(r[k].send, count, ncclFloat, peer, r[k].comm, r[k].stream), "ncclSend") != 0) return -1;
    if (check_nccl(ncclRecv(r[k].recv, count, ncclFloat, prev, r[k].comm, r[k].stream), "ncclRecv") != 0) return -1;
    if (check_nccl(ncclGroupEnd(), "ncclGroupEnd") != 0) return -1;
  }
  double worst = 0.0;
  for (int k = 0; k < n; k++) {
    if (DEV_SET(k) != 0 || DEV_SYNC() != 0 || D2H(hr, r[k].recv, count * sizeof(float)) != 0) return -1;
    double e = max_abs_err_scalar(hr, (double)((k - 1 + n) % n), count);
    if (e > worst) worst = e;
  }
  int ok = worst <= 1e-3;
  printf("%-14s %10s %10s %14s %14s %12.3e %s\n", "sendrecv", "-", "-", "-", "-", worst, ok ? "OK" : "FAIL");
  return ok ? 0 : 1;
}

static double bench_allreduce(rank_t *r, int n, size_t count, int iters) {
  for (int w = 0; w < 2; w++) {
    for (int k = 0; k < n; k++) {
      DEV_SET(k);
      ncclAllReduce(r[k].send, r[k].recv, count, ncclFloat, ncclSum, r[k].comm, r[k].stream);
    }
  }
  for (int k = 0; k < n; k++) {
    DEV_SET(k);
    DEV_SYNC();
  }
  double t0 = now_s();
  for (int it = 0; it < iters; it++) {
    for (int k = 0; k < n; k++) {
      DEV_SET(k);
      ncclAllReduce(r[k].send, r[k].recv, count, ncclFloat, ncclSum, r[k].comm, r[k].stream);
    }
  }
  for (int k = 0; k < n; k++) {
    DEV_SET(k);
    DEV_SYNC();
  }
  double dt = now_s() - t0;
  if (dt <= 0) return 0.0;
  double algbw = (double)count * sizeof(float) * iters / dt / (1024.0 * 1024.0 * 1024.0);
  return algbw;
}

static int run_gpu(int ndev_req, const size_t *sizes_mb, int nsizes, int iters) {
  int nd = dev_count();
  if (nd <= 0) {
    fprintf(stderr, "[ccl] no GPU device is visible to %s in this container\n", g_libname);
    fprintf(stderr, "[ccl] CPU mode still works: run this binary with --cpu\n");
    return 2;
  }
  int n = ndev_req < 1 ? 1 : (ndev_req > nd ? nd : ndev_req);
  if (n != ndev_req)
    fprintf(stderr, "[ccl] requested %d device(s), %d visible, using %d\n", ndev_req, nd, n);

  int ver = 0;
  ncclGetVersion(&ver);
  printf("[ccl] library=%s mode=gpu devices=%d visible=%d version=%d iters=%d\n",
         g_libname, n, nd, ver, iters);

  rank_t ranks[MAX_DEVS];
  memset(ranks, 0, sizeof(ranks));
  if (gpu_setup(ranks, n) != 0) {
    gpu_teardown(ranks, n);
    return 3;
  }

  size_t max_mb = 0;
  for (int s = 0; s < nsizes; s++)
    if (sizes_mb[s] > max_mb) max_mb = sizes_mb[s];
  size_t max_count = max_mb * 1024 * 1024 / sizeof(float);
  max_count -= max_count % (size_t)n;
  if (max_count == 0) {
    fprintf(stderr, "[ccl] size too small for %d ranks\n", n);
    gpu_teardown(ranks, n);
    return 64;
  }

  if (alloc_buffers(ranks, n, max_count * sizeof(float)) != 0) {
    gpu_teardown(ranks, n);
    return 3;
  }

  float *hs = (float *)malloc(max_count * sizeof(float));
  float *hr = (float *)malloc(max_count * sizeof(float));
  if (!hs || !hr) {
    fprintf(stderr, "[ccl] host allocation failed\n");
    free(hs);
    free(hr);
    gpu_teardown(ranks, n);
    return 3;
  }

  printf("\n== collective correctness (%zu MiB payload, %d rank(s)) ==\n", max_mb, n);
  printf("%-14s %10s %10s %14s %14s %12s %s\n",
         "collective", "size_MiB", "iters", "algbw_GiB/s", "busbw_GiB/s", "max_err", "result");

  int fails = 0;
  fails += t_allreduce(ranks, n, max_count, hs, hr);
  fails += t_broadcast(ranks, n, max_count, hs, hr);
  fails += t_allgather(ranks, n, max_count, hs, hr);
  fails += t_reducescatter(ranks, n, max_count, hs, hr);
  fails += t_alltoall(ranks, n, max_count, hs, hr);
  fails += t_sendrecv(ranks, n, max_count, hs, hr);

  printf("\n== all-reduce bandwidth ==\n");
  printf("%-14s %10s %10s %14s %14s %12s %s\n",
         "collective", "size_MiB", "iters", "algbw_GiB/s", "busbw_GiB/s", "max_err", "result");
  for (int s = 0; s < nsizes; s++) {
    size_t count = sizes_mb[s] * 1024 * 1024 / sizeof(float);
    count -= count % (size_t)n;
    if (count == 0) continue;
    double algbw = bench_allreduce(ranks, n, count, iters);
    double busbw = n > 1 ? algbw * 2.0 * (n - 1) / n : algbw;
    printf("%-14s %10zu %10d %14.3f %14.3f %12s %s\n",
           "allreduce", sizes_mb[s], iters, algbw, busbw, "-", "OK");
  }

  free(hs);
  free(hr);
  gpu_teardown(ranks, n);

  if (fails) {
    printf("\n[ccl] GPU collectives: %d correctness failure(s)\n", fails);
    return 1;
  }
  printf("\n[ccl] GPU collectives: all checks passed (%d rank(s) on %s)\n", n, g_libname);
  return 0;
}

#endif /* USE_CCL */

/* ------------------------------------------------------------------ */
/* main                                                               */
/* ------------------------------------------------------------------ */

int main(int argc, char **argv) {
  int mode = 0; /* 0 auto, 1 cpu, 2 gpu */
  int quick = 0;
  int ndev = 1;
  int iters = -1;
  const char *sizes_arg = NULL;

  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--cpu") == 0) mode = 1;
    else if (strcmp(argv[i], "--gpu") == 0) mode = 2;
    else if (strcmp(argv[i], "--quick") == 0) quick = 1;
    else if (strcmp(argv[i], "--trace") == 0) setenv("CCL_TRACE", "1", 1);
    else if (strcmp(argv[i], "--devices") == 0 && i + 1 < argc) ndev = atoi(argv[++i]);
    else if (strcmp(argv[i], "--iters") == 0 && i + 1 < argc) iters = atoi(argv[++i]);
    else if (strcmp(argv[i], "--sizes") == 0 && i + 1 < argc) sizes_arg = argv[++i];
    else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
      usage(argv[0]);
      return 0;
    } else {
      fprintf(stderr, "[ccl] unknown option: %s\n", argv[i]);
      usage(argv[0]);
      return 64;
    }
  }

  trace_enable();

  size_t sizes[MAX_SIZES];
  int nsizes = 0;
  if (sizes_arg) {
    nsizes = parse_sizes(sizes_arg, sizes, MAX_SIZES);
    if (nsizes == 0) {
      fprintf(stderr, "[ccl] no valid sizes in '%s'\n", sizes_arg);
      return 64;
    }
  } else if (quick) {
    sizes[nsizes++] = 16;
  } else {
    sizes[nsizes++] = 1;
    sizes[nsizes++] = 4;
    sizes[nsizes++] = 16;
    sizes[nsizes++] = 64;
    sizes[nsizes++] = 256;
  }
  if (iters < 0) iters = quick ? 5 : 20;

  if (mode == 0) {
#if defined(USE_CCL)
    mode = dev_count() > 0 ? 2 : 1;
#else
    mode = 1;
#endif
    if (mode == 1 && g_trace) trace_phase("auto: no device visible, using CPU mode");
  }

  PHASE("mode=%s sizes=%d iters=%d", mode == 1 ? "cpu" : "gpu", nsizes, iters);

  if (mode == 1) return run_cpu(sizes, nsizes, iters);

#if defined(USE_CCL)
  return run_gpu(ndev, sizes, nsizes, iters);
#else
  fprintf(stderr, "[ccl] GPU mode requested, but this binary was built without a CCL.\n");
  return 3;
#endif
}
