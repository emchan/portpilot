#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.
#
# RCCL collective test, run inside a Podman container.
# - builds ../ccl_collectives.c against RCCL (the ROCm counterpart of NCCL)
# - runs the CPU/OpenMP reference all-reduce
# - runs the single-GPU collective set (all-reduce, broadcast, all-gather,
#   reduce-scatter, all-to-all, send/recv) with world size 1 by default
#
# Usage: bash ./test_rccl.sh [--cpu|--gpu] [--quick] [--devices N]
#                            [--image IMG] [--trace] [--profile [nsys|ncu]]
#   --cpu       CPU reference only
#   --gpu       GPU collectives only (exit 2 when no GPU is available)
#   --quick     one 16 MiB size, 5 iterations
#   --devices N ranks/devices for the GPU path (default 1)
#   --image IMG container image (default rocm/dev-ubuntu-24.04:latest)
#   --trace     strace + RCCL debug logs + stack dumps (CCL_TRACE=1)
#   --profile   Nsight profile (default nsys; ncu for Nsight Compute)
#
# Env:
#   CCL_IMAGE        container image override
#   CCL_SIZES_MB     comma-separated MiB sizes for the sweep
#   CCL_ITERS        timed iterations per size
#   CCL_DEVICES      devices for the GPU path
#   CCL_LOG_DIR      where trace/profile artifacts are written (default ./ccl-trace)
#   CCL_TRACE_DIR    alias for CCL_LOG_DIR
#   CCL_GDB=1        with --trace: attach gdb and dump stacks
#   CCL_TRACE_LIBS=1 with --trace: LD_DEBUG=libs (dynamic linker calls)
#   CCL_PROFILE_INSTALL=0  do not install Nsight Systems in the container
#   HIPCC, HIPCC_FLAGS compiler overrides
#
# Requires: podman. GPU passthrough needs /dev/kfd and /dev/dri on the host;
# without them the GPU run is skipped and the CPU run still works.

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../ccl_common.sh
source "$here/../ccl_common.sh"

usage() {
  awk '/^# Usage/ { on = 1 } on && /^#/ { sub(/^# ?/, ""); print; next } on { exit }' "$0"
}

image="${CCL_IMAGE:-docker.io/rocm/dev-ubuntu-24.04:latest}"
mode=auto
quick=0
devices="${CCL_DEVICES:-8}"
orig_args=("$@")

while (($#)); do
  case "$1" in
    --cpu) mode=cpu ;;
    --gpu) mode=gpu ;;
    --quick) quick=1 ;;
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
ccl_reexec "$image" "$want_gpu" amd "$here/test_rccl.sh" "${orig_args[@]}"

# ---- inside the Podman container ----

quick_args=()
((quick)) && quick_args=(--quick)
size_args=()
[[ -n "${CCL_SIZES_MB:-}" ]] && size_args=(--sizes "$CCL_SIZES_MB")
iter_args=()
[[ -n "${CCL_ITERS:-}" ]] && iter_args=(--iters "$CCL_ITERS")

logdir=""
if ccl_trace_enabled || ccl_profile_enabled; then logdir="$(ccl_trace_dir rccl)"; fi

build="$(mktemp -d "${TMPDIR:-/tmp}/ccl-build.XXXXXX")"
trap 'rm -rf "$build"' EXIT
bin="$build/ccl_collectives"
src="$CCL_HWTEST_ROOT/ccl_collectives.c"
hipcc="${HIPCC:-hipcc}"
hipcc_flags=()
[[ -n "${HIPCC_FLAGS:-}" ]] && hipcc_flags=(${HIPCC_FLAGS})

have_cmd "$hipcc" || ccl_die "hipcc not found in the container ($image)"

# Detect RCCL headers and library. The ROCm container images ship the headers
# under /opt/rocm/include/rccl/rccl.h and the library under /opt/rocm/lib.
# If either is missing and we have root + apt-get, install the versioned dev
# package (named "amdrocm-rccl-dev<ver>" in the ROCm repos, hence the glob).
rccl_header=0
[[ -e /opt/rocm/include/rccl/rccl.h || -e /opt/rocm/include/rccl.h ]] && rccl_header=1
rccl_lib=0
ldconfig -p 2>/dev/null | grep -q 'librccl\.so' && rccl_lib=1
[[ -e /opt/rocm/lib/librccl.so ]] && rccl_lib=1

if { (( ! rccl_header )) || (( ! rccl_lib )); } && [[ "$(id -u)" == 0 ]] && have_cmd apt-get; then
  ccl_warn "RCCL headers/library missing; trying: apt-get install -y 'amdrocm-rccl-dev*'"
  apt-get update -qq >/dev/null 2>&1 || true
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq 'amdrocm-rccl-dev*' >/dev/null 2>&1 || true
  ldconfig -p 2>/dev/null | grep -q 'librccl\.so' && rccl_lib=1
  [[ -e /opt/rocm/lib/librccl.so ]] && rccl_lib=1
  [[ -e /opt/rocm/include/rccl/rccl.h || -e /opt/rocm/include/rccl.h ]] && rccl_header=1
fi

if (( rccl_header && rccl_lib )); then
  ccl_log "building the RCCL test"
  if [[ "$mode" != gpu ]]; then
    # CPU path: pure OpenMP reference, no CCL library needed.
    gcc -O3 -fopenmp -DCCL_TRACE_STACKS -Wl,--export-dynamic \
      -o "$bin" "$src" -lm || ccl_die "RCCL test build failed"
  else
    # GPU path: use both USE_CCL and USE_RCCL. The source is compiled as plain
    # C (-x c), so hipcc does not auto-define __HIP_PLATFORM_AMD__; the HIP
    # headers pulled in by rccl.h require it explicitly.
    "$hipcc" -O3 -DUSE_CCL -DUSE_RCCL -D__HIP_PLATFORM_AMD__ -DCCL_TRACE_STACKS -Wl,--export-dynamic \
      -I/opt/rocm/include -L/opt/rocm/lib \
      "${hipcc_flags[@]+"${hipcc_flags[@]}"}" \
      -o "$bin" "$src" -lrccl -lm || ccl_die "RCCL test build failed"
  fi
else
  ccl_warn "RCCL headers/library not found in the image; building the CPU-only reference"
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
  ccl_log "RCCL single-GPU collectives ($devices device(s))"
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

exit "$rc"
