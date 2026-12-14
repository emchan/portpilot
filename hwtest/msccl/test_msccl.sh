#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.
#
# MSCCL collective test, run inside a Podman container.
# MSCCL is a separate collective library layered over the NCCL API, so it gets
# its own subfolder rather than living under a single vendor's directory.
# - builds ../ccl_collectives.c against libmsccl when MSCCL is available
# - runs the CPU/OpenMP reference all-reduce
# - runs the single-GPU collective set with world size 1 by default
#
# Usage: bash ./test_msccl.sh [--cpu|--gpu] [--quick] [--devices N]
#                             [--image IMG] [--build] [--trace] [--profile [nsys|ncu]]
#   --cpu       CPU reference only
#   --gpu       GPU collectives only (exit 2 when MSCCL/GPU is unavailable)
#   --quick     one 16 MiB size, 5 iterations
#   --devices N ranks/devices for the GPU path (default 1)
#   --image IMG container image (default nvidia/cuda:12.8.1-devel-ubuntu24.04)
#   --build     clone and build microsoft/msccl in the container (slow)
#   --trace     strace + MSCCL/NCCL debug logs + stack dumps (CCL_TRACE=1)
#   --profile   Nsight profile (default nsys; ncu for Nsight Compute)
#
# Env:
#   MSCCL_HOME       prebuilt MSCCL tree (searched for nccl.h and libmsccl.so)
#   MSCCL_BUILD=1    same as --build
#   CCL_IMAGE        container image override
#   CCL_SIZES_MB     comma-separated MiB sizes for the sweep
#   CCL_ITERS        timed iterations per size
#   CCL_DEVICES      devices for the GPU path
#   CCL_LOG_DIR      where trace/profile artifacts are written (default ./ccl-trace)
#   CCL_TRACE_DIR    alias for CCL_LOG_DIR
#   CCL_GDB=1        with --trace: attach gdb and dump stacks
#   CCL_TRACE_LIBS=1 with --trace: LD_DEBUG=libs (dynamic linker calls)
#   CCL_PROFILE_INSTALL=0  do not install Nsight Systems in the container
#   NVCC, NVCC_FLAGS compiler overrides
#
# Requires: podman. Without MSCCL_HOME (or --build) the GPU test is skipped and
# the CPU reference still runs. GPU passthrough needs the NVIDIA Container
# Toolkit (CDI) on the host.

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../ccl_common.sh
source "$here/../ccl_common.sh"

usage() {
  awk '/^# Usage/ { on = 1 } on && /^#/ { sub(/^# ?/, ""); print; next } on { exit }' "$0"
}

image="${CCL_IMAGE:-docker.io/nvidia/cuda:12.8.1-devel-ubuntu24.04}"
mode=auto
quick=0
devices="${CCL_DEVICES:-1}"
build_msccl="${MSCCL_BUILD:-0}"
orig_args=("$@")

while (($#)); do
  case "$1" in
    --cpu) mode=cpu ;;
    --gpu) mode=gpu ;;
    --quick) quick=1 ;;
    --build) build_msccl=1 ;;
    --trace) export CCL_TRACE=1 ;;
    --profile=*) export CCL_PROFILE="${1#--profile=}" ;;
    --profile)
      if (($# >= 2)) && [[ "$2" != --* ]]; then export CCL_PROFILE="$2"; shift
      else export CCL_PROFILE=nsys; fi ;;
    --devices)
      (($# >= 2)) || ccl_die "--devices needs a value"
      devices="$2"; shift ;;
    --image)
      (($# >= 2)) || ccl_die "--image needs a value"
      image="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) ccl_warn "unknown argument '$1' (ignored)" ;;
  esac
  shift
done

want_gpu=1
[[ "$mode" == cpu ]] && want_gpu=0
ccl_reexec "$image" "$want_gpu" nvidia "$here/test_msccl.sh" "${orig_args[@]}"

# ---- inside the Podman container ----

quick_args=()
((quick)) && quick_args=(--quick)
size_args=()
[[ -n "${CCL_SIZES_MB:-}" ]] && size_args=(--sizes "$CCL_SIZES_MB")
iter_args=()
[[ -n "${CCL_ITERS:-}" ]] && iter_args=(--iters "$CCL_ITERS")

logdir=""
if ccl_trace_enabled || ccl_profile_enabled; then logdir="$(ccl_trace_dir msccl)"; fi

build="$(mktemp -d "${TMPDIR:-/tmp}/ccl-build.XXXXXX")"
trap 'rm -rf "$build"' EXIT
bin="$build/ccl_collectives"
src="$CCL_HWTEST_ROOT/ccl_collectives.c"
nvcc="${NVCC:-nvcc}"
nvcc_flags=()
[[ -n "${NVCC_FLAGS:-}" ]] && nvcc_flags=(${NVCC_FLAGS})
msccl_home="${MSCCL_HOME:-}"

have_cmd "$nvcc" || ccl_die "nvcc not found in the container ($image)"

if [[ -z "$msccl_home" && "$build_msccl" == 1 ]]; then
  ccl_log "cloning and building MSCCL (this can take a while)"
  have_cmd git || { apt-get update -qq && apt-get install -y -qq git; }
  have_cmd make || { apt-get update -qq && apt-get install -y -qq make build-essential; }
  git clone --recursive --depth 1 https://github.com/microsoft/msccl.git "$build/msccl" \
    || ccl_die "MSCCL clone failed"
  ( cd "$build/msccl" && make -j"$(nproc)" ) || ccl_die "MSCCL build failed"
  msccl_home="$build/msccl"
fi

msccl_lib=""
msccl_inc=""
if [[ -n "$msccl_home" && -d "$msccl_home" ]]; then
  msccl_lib="$(find "$msccl_home" -name 'libmsccl.so*' -type f 2>/dev/null | head -n1)"
  msccl_inc="$(find "$msccl_home" -name nccl.h -type f 2>/dev/null | head -n1)"
fi

if [[ -n "$msccl_lib" && -n "$msccl_inc" ]]; then
  libdir="$(dirname "$msccl_lib")"
  incdir="$(dirname "$msccl_inc")"
  ccl_log "building the MSCCL test (lib: $msccl_lib)"
  "$nvcc" -O3 -DUSE_CCL -DUSE_MSCCL -DCCL_TRACE_STACKS -Xcompiler -rdynamic \
    -Xcompiler -fopenmp -I"$incdir" -L"$libdir" \
    -Xlinker -rpath -Xlinker "$libdir" \
    "${nvcc_flags[@]+"${nvcc_flags[@]}"}" \
    -o "$bin" "$src" -lmsccl -lnccl -lgomp -lm || ccl_die "MSCCL test build failed"
else
  ccl_warn "MSCCL not found (set MSCCL_HOME or pass --build); building the CPU-only reference"
  have_cmd gcc || ccl_die "gcc not found in the container"
  gcc -O3 -fopenmp -DCCL_TRACE_STACKS -Wl,--export-dynamic \
    -o "$bin" "$src" -lm || ccl_die "CPU test build failed"
fi

rc=0
if [[ "$mode" != gpu ]]; then
  ccl_log "CPU reference all-reduce"
  ccl_exec "$logdir" cpu -- "$bin" --cpu \
    "${quick_args[@]+"${quick_args[@]}"}" \
    "${size_args[@]+"${size_args[@]}"}" \
    "${iter_args[@]+"${iter_args[@]}"}"
  rc=$?
fi

if [[ "$mode" != cpu ]]; then
  if [[ -z "$msccl_lib" || -z "$msccl_inc" ]]; then
    if [[ "$mode" == gpu ]]; then
      ccl_warn "MSCCL is not available; set MSCCL_HOME or use --build"
      exit 2
    fi
    ccl_warn "MSCCL is not available; GPU test skipped (CPU reference ran)"
  else
    ccl_log "MSCCL single-GPU collectives ($devices device(s))"
    ccl_exec "$logdir" gpu -- "$bin" --gpu --devices "$devices" \
      "${quick_args[@]+"${quick_args[@]}"}" \
      "${size_args[@]+"${size_args[@]}"}" \
      "${iter_args[@]+"${iter_args[@]}"}"
    gpu_rc=$?
    if ((gpu_rc == 2)); then
      if [[ "$mode" == gpu ]]; then
        ccl_warn "no GPU available in the container; see CCL.md for Podman GPU passthrough"
        exit 2
      fi
      ccl_warn "GPU not available in the container; GPU test skipped"
    else
      rc=$gpu_rc
    fi
  fi
fi

exit "$rc"
