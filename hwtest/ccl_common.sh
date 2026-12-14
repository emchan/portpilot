#!/usr/bin/env bash
# ccl_common.sh - shared helpers for the CCL test scripts (sourced, not run).
#
# Provides: Podman re-exec, GPU passthrough flags, trace-mode plumbing
# (strace, NCCL/RCCL/MSCCL debug logs, optional gdb stack dumps).
#
# WARNING: AI-generated and provided "as is". Review before running.

CCL_HWTEST_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

ccl_log()  { printf '\n==> %s\n' "$*"; }
ccl_info() { printf '    %s\n' "$*"; }
ccl_warn() { printf '[ccl] WARN: %s\n' "$*" >&2; }
ccl_die()  { printf '[ccl] ERROR: %s\n' "$*" >&2; exit 2; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

ccl_in_container() {
  [[ -f /run/.containerenv ]] || [[ -f /.dockerenv ]] || [[ "${CCL_IN_CONTAINER:-0}" == 1 ]]
}

ccl_trace_enabled() { [[ "${CCL_TRACE:-0}" != 0 && -n "${CCL_TRACE:-}" ]]; }

# NVIDIA GPU flags for `podman run`, one argument per line (empty if unavailable).
# Order: CDI -> NVIDIA Container Toolkit -> manual device + driver bind mounts.
ccl_nvidia_gpu_args() {
  if [[ -f /etc/cdi/nvidia.yaml ]] || [[ -f /var/run/cdi/nvidia.yaml ]]; then
    printf '%s\n' --device nvidia.com/gpu=all
    return 0
  fi
  if have_cmd nvidia-container-toolkit || have_cmd nvidia-container-runtime; then
    printf '%s\n' --gpus all
    return 0
  fi
  # Manual fallback: pass the device nodes and the host driver userspace.
  # Works when the host driver matches the container's CUDA userland, but it
  # bypasses the toolkit's version checks.
  [[ -e /dev/nvidia0 && -e /dev/nvidiactl ]] || return 0
  ccl_warn "NVIDIA Container Toolkit/CDI not found; using manual device + driver bind mounts" >&2
  local dev
  for dev in /dev/nvidia0 /dev/nvidiactl /dev/nvidia-uvm /dev/nvidia-uvm-tools /dev/nvidia-modeset; do
    [[ -e "$dev" ]] && printf '%s\n' --device "$dev"
  done
  local lib path
  for lib in libcuda.so.1 libnvidia-ptxjitcompiler.so.1 libnvidia-ml.so.1; do
    path="$(ldconfig -p 2>/dev/null | awk -v l="$lib" '$1==l && /x86-64/ {print $NF; exit}')"
    [[ -n "$path" ]] && printf '%s\n' -v "$path:$path:ro"
  done
}

# AMD GPU flags for `podman run`, one argument per line (empty if unavailable).
ccl_amd_gpu_args() {
  [[ -e /dev/kfd ]] || return 0
  printf '%s\n' --device /dev/kfd --device /dev/dri --security-opt seccomp=unconfined
  if [[ "$(podman info --format '{{.Host.Security.Rootless}}' 2>/dev/null)" == true ]]; then
    printf '%s\n' --group-add keep-groups
  else
    local g gid
    for g in video render; do
      gid="$(getent group "$g" | cut -d: -f3)"
      [[ -n "$gid" ]] && printf '%s\n' --group-add "$gid"
    done
  fi
}

# Re-exec the script inside a Podman container unless we are already in one.
# usage: ccl_reexec <image> <want_gpu:0|1> <vendor:nvidia|amd> <script> [args...]
ccl_reexec() {
  local image="$1" want_gpu="$2" vendor="$3" script="$4"
  shift 4
  ccl_in_container && return 0

  have_cmd podman || ccl_die "podman is required: the CCL tests only run inside a Podman container"

  local -a run=(run --rm -i --security-opt label=disable -w "$PWD"
                -v "$CCL_HWTEST_ROOT:$CCL_HWTEST_ROOT:z")
  if [[ "$PWD" != "$CCL_HWTEST_ROOT" && "$PWD" != "$CCL_HWTEST_ROOT"/* ]]; then
    run+=(-v "$PWD:$PWD:z")
  fi
  [[ -t 0 && -t 1 ]] && run+=(-t)
  ccl_trace_enabled && run+=(--cap-add=SYS_PTRACE)

  if [[ "$want_gpu" == 1 ]]; then
    local -a gpu=()
    case "$vendor" in
      nvidia) mapfile -t gpu < <(ccl_nvidia_gpu_args) ;;
      amd)    mapfile -t gpu < <(ccl_amd_gpu_args) ;;
      *)      ccl_die "unknown GPU vendor '$vendor'" ;;
    esac
    if ((${#gpu[@]})); then
      run+=("${gpu[@]}")
    else
      ccl_warn "no $vendor GPU passthrough configured for Podman; the GPU test will be skipped inside the container"
    fi
  fi

  # Forward the knobs the tests understand (and nothing that could break the container).
  local name value
  while IFS='=' read -r name value; do
    [[ "$name" == CCL_IN_CONTAINER ]] && continue
    case "$name" in
      CCL_*|NCCL_*|RCCL_*|MSCCL_*|HIP_VISIBLE_DEVICES|CUDA_VISIBLE_DEVICES|HSA_OVERRIDE_GFX_VERSION)
        run+=(-e "$name=$value") ;;
    esac
  done < <(env)
  run+=(-e CCL_IN_CONTAINER=1)

  ccl_log "starting Podman container: $image"
  exec podman "${run[@]}" "$image" bash "$script" "$@"
}

# Directory for trace artifacts (created on demand).
ccl_trace_dir() {
  local lib="$1"
  local root="${CCL_TRACE_DIR:-$PWD/ccl-trace}"
  local dir="$root/$lib-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dir" && printf '%s\n' "$dir"
}

# Install trace tools inside the (ephemeral) container when missing.
ccl_trace_prepare() {
  local -a need=()
  have_cmd strace || need+=(strace)
  if [[ "${CCL_GDB:-0}" == 1 ]]; then have_cmd gdb || need+=(gdb); fi
  ((${#need[@]})) || return 0
  if [[ "${CCL_TRACE_INSTALL:-1}" == 1 && "$(id -u)" == 0 ]] && have_cmd apt-get; then
    ccl_log "installing trace tools in container: ${need[*]}"
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${need[@]}" || \
      ccl_warn "could not install ${need[*]}; tracing will be partial"
  else
    ccl_warn "missing trace tools: ${need[*]} (run as root or install them in the image)"
  fi
}

# Run a command, optionally under strace with CCL debug logs and a gdb stack dump.
# usage: ccl_run <logdir> <label> -- <command...>
ccl_run() {
  local logdir="$1" label="$2"
  shift 2
  [[ "${1:-}" == "--" ]] && shift

  if ! ccl_trace_enabled; then
    "$@"
    return $?
  fi

  mkdir -p "$logdir"
  ccl_trace_prepare "$logdir"
  export NCCL_DEBUG="${NCCL_DEBUG:-INFO}"
  export NCCL_DEBUG_SUBSYS="${NCCL_DEBUG_SUBSYS:-INIT,COLL,NET,GRAPH}"
  export NCCL_DEBUG_FILE="$logdir/nccl-$label.%p.log"
  [[ "${CCL_TRACE_LIBS:-0}" == 1 ]] && export LD_DEBUG=libs

  local -a strace_cmd=()
  if have_cmd strace; then
    local filter="${CCL_STRACE_FILTER:-%process,%network,openat,ioctl,mmap,munmap}"
    strace_cmd=(strace -f -tt -T -s 160 -e "trace=$filter" -o "$logdir/strace-$label.log")
  else
    ccl_warn "strace unavailable; running without syscall trace"
  fi

  local rc=0
  if [[ "${CCL_GDB:-0}" == 1 ]] && have_cmd gdb; then
    "${strace_cmd[@]}" "$@" >"$logdir/run-$label.log" 2>&1 &
    local pid=$!
    sleep "${CCL_GDB_DELAY:-2}"
    local child
    child="$(pgrep -P "$pid" 2>/dev/null | head -n1)"
    gdb -q -batch -p "${child:-$pid}" -ex 'thread apply all bt' \
      >"$logdir/gdb-$label.log" 2>&1 || true
    wait "$pid"; rc=$?
    cat "$logdir/run-$label.log"
  else
    "${strace_cmd[@]}" "$@" 2>&1 | tee "$logdir/run-$label.log"
    rc=${PIPESTATUS[0]}
  fi

  unset LD_DEBUG
  ccl_info "trace artifacts: $logdir"
  return "$rc"
}
