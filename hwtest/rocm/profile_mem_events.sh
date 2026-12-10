#!/usr/bin/env bash
set -u

# WARNING: This script is AI-generated and provided "as is". Use at your own risk. Review before running.

# Profile memory events of a program (best effort).
# Each enabled collector runs the program once and records its output plus the
# pgmigrate_success / pgmigrate_fail deltas from /proc/vmstat:
#   - baseline      plain run (no instrumentation)
#   - perf-stat     perf stat -e cycles,instructions,cache-misses
#   - perf-record   perf record -e mm:mm_migrate_pages (+ perf report)
#   - trace-cmd     trace-cmd record -e migrate -e mm_migrate_pages (+ report)
#   - amduprof      AMDuProfCLI collect --event power
# It also snapshots AMD GPU debugfs counters (before/after):
#   - /sys/kernel/debug/dri/*/amdgpu_vm_info
#   - /sys/kernel/debug/dri/0/amdgpu_vram_mm and amdgpu_gtt_mm
#   - /sys/kernel/debug/kfd/proc/*/stats
#   - grep -R migrate /sys/kernel/debug (capped, after the run)
#
# Usage:
#   sudo bash ./profile_mem_events.sh [options] -- <program> [args...]
#
# Options:
#   --out DIR          output directory (default: mem-profile-<timestamp>)
#   --skip-baseline    do not run the plain baseline run
#   --skip-perf-stat   --skip-perf-record   --skip-trace
#   --skip-amduprof    --skip-debugfs       --no-report
#
# Most collectors need root (perf events, tracepoints, debugfs), so run with
# sudo. Without root the script still runs and records what it can.

log()  { printf '\n==> %s\n' "$*"; }
warn() { printf '\n[WARN] %s\n' "$*" >&2; }
die()  { printf '\n[ERROR] %s\n' "$*" >&2; exit 1; }

have_cmd() { command -v "$1" >/dev/null 2>&1; }

OUT="mem-profile-$(date +%Y%m%d-%H%M%S)"
DO_BASELINE=1
DO_PERF_STAT=1
DO_PERF_RECORD=1
DO_TRACE=1
DO_AMDUPROF=1
DO_DEBUGFS=1
DO_REPORT=1
PROGRAM=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) OUT="${2:-}"; [[ -n "$OUT" ]] || die "--out needs a directory"; shift 2 ;;
    --skip-baseline) DO_BASELINE=0; shift ;;
    --skip-perf-stat) DO_PERF_STAT=0; shift ;;
    --skip-perf-record) DO_PERF_RECORD=0; shift ;;
    --skip-trace) DO_TRACE=0; shift ;;
    --skip-amduprof) DO_AMDUPROF=0; shift ;;
    --skip-debugfs) DO_DEBUGFS=0; shift ;;
    --no-report) DO_REPORT=0; shift ;;
    --) shift; PROGRAM=("$@"); break ;;
    -*) warn "Unknown option '$1' (ignoring)"; shift ;;
    *) PROGRAM=("$@"); break ;;
  esac
done

[[ "${#PROGRAM[@]}" -gt 0 ]] || die "Usage: $0 [options] -- <program> [args...]"
if ! command -v "${PROGRAM[0]}" >/dev/null 2>&1 && [[ ! -x "${PROGRAM[0]}" ]]; then
  die "Program not found or not executable: ${PROGRAM[0]}"
fi

mkdir -p "$OUT" || die "Cannot create output directory: $OUT"
OUT="$(cd "$OUT" && pwd)"
: >"$OUT/pgmigrate-summary.txt"

if [[ "${EUID}" -ne 0 ]]; then
  warn "Not running as root: perf record, trace-cmd and debugfs reads will likely fail."
  warn "  Re-run as: sudo bash $0 -- ${PROGRAM[*]}"
fi

log "Profiling: ${PROGRAM[*]}"
echo "  Output directory: $OUT"

vmstat_value() {
  local v
  v="$(awk -v k="$1" '$1 == k {print $2}' /proc/vmstat 2>/dev/null)"
  echo "${v:-0}"
}

# Run a command, tee its output to a log, and record pgmigrate deltas.
run_with_snapshot() {
  local tag="$1"
  shift
  log "[$tag] $*"

  local before_s before_f after_s after_f rc=0 delta
  before_s="$(vmstat_value pgmigrate_success)"
  before_f="$(vmstat_value pgmigrate_fail)"

  "$@" 2>&1 | tee "$OUT/$tag.log"
  rc=${PIPESTATUS[0]}

  after_s="$(vmstat_value pgmigrate_success)"
  after_f="$(vmstat_value pgmigrate_fail)"
  delta="pgmigrate_success=$((after_s - before_s)) pgmigrate_fail=$((after_f - before_f))"
  printf '[%s] rc=%d %s\n' "$tag" "$rc" "$delta" | tee -a "$OUT/$tag.log"
  printf '%-14s rc=%-3d %s\n' "$tag" "$rc" "$delta" >>"$OUT/pgmigrate-summary.txt"
  return "$rc"
}

dump_debugfs() {
  local tag="$1"
  local dir="$OUT/debugfs-$tag"
  mkdir -p "$dir"

  if [[ ! -d /sys/kernel/debug ]] || ! ls /sys/kernel/debug >/dev/null 2>&1; then
    echo "debugfs not accessible. Mount it with: sudo mount -t debugfs none /sys/kernel/debug" >"$dir/NOT_AVAILABLE.txt"
    return 0
  fi

  local f
  for f in /sys/kernel/debug/dri/*/amdgpu_vm_info; do
    [[ -r "$f" ]] || continue
    { echo "== $f =="; cat "$f"; } >>"$dir/amdgpu_vm_info.txt" 2>&1
  done
  for f in /sys/kernel/debug/dri/0/amdgpu_vram_mm /sys/kernel/debug/dri/0/amdgpu_gtt_mm; do
    [[ -r "$f" ]] || continue
    { echo "== $f =="; cat "$f"; } >>"$dir/amdgpu_mm.txt" 2>&1
  done
  for f in /sys/kernel/debug/kfd/proc/*/stats; do
    [[ -r "$f" ]] || continue
    { echo "== $f =="; cat "$f"; } >>"$dir/kfd_stats.txt" 2>&1
  done
  if [[ "$tag" == "after" ]]; then
    timeout 30 grep -R migrate /sys/kernel/debug 2>/dev/null | head -n 2000 >"$dir/debugfs-migrate.txt" || true
  fi
}

# ---------------------------------------------------------------------------
# Collectors
# ---------------------------------------------------------------------------

[[ "$DO_DEBUGFS" -eq 1 ]] && dump_debugfs before

if [[ "$DO_BASELINE" -eq 1 ]]; then
  run_with_snapshot baseline "${PROGRAM[@]}"
fi

if [[ "$DO_PERF_STAT" -eq 1 ]]; then
  if have_cmd perf; then
    run_with_snapshot perf-stat perf stat -e cycles,instructions,cache-misses -- "${PROGRAM[@]}"
  else
    warn "perf not found; skipping perf stat"
  fi
fi

if [[ "$DO_PERF_RECORD" -eq 1 ]]; then
  if have_cmd perf; then
    run_with_snapshot perf-record perf record -e mm:mm_migrate_pages -o "$OUT/perf.data" -- "${PROGRAM[@]}"
    if [[ "$DO_REPORT" -eq 1 && -s "$OUT/perf.data" ]]; then
      log "perf report -> $OUT/perf-report.txt"
      perf report --stdio -i "$OUT/perf.data" >"$OUT/perf-report.txt" 2>&1 \
        || warn "perf report failed (see $OUT/perf-report.txt)"
    fi
  else
    warn "perf not found; skipping perf record"
  fi
fi

if [[ "$DO_TRACE" -eq 1 ]]; then
  if have_cmd trace-cmd; then
    run_with_snapshot trace-cmd trace-cmd record -o "$OUT/trace.dat" -e migrate -e mm_migrate_pages -- "${PROGRAM[@]}"
    if [[ "$DO_REPORT" -eq 1 && -s "$OUT/trace.dat" ]]; then
      log "trace-cmd report -> $OUT/trace-report.txt"
      trace-cmd report -i "$OUT/trace.dat" >"$OUT/trace-report.txt" 2>&1 \
        || warn "trace-cmd report failed (see $OUT/trace-report.txt)"
    fi
  else
    warn "trace-cmd not found; skipping trace-cmd"
  fi
fi

if [[ "$DO_AMDUPROF" -eq 1 ]]; then
  if have_cmd AMDuProfCLI; then
    run_with_snapshot amduprof AMDuProfCLI collect --event power -- "${PROGRAM[@]}"
  else
    warn "AMDuProfCLI not found; skipping AMDuProf power collection"
  fi
fi

[[ "$DO_DEBUGFS" -eq 1 ]] && dump_debugfs after

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

log "Summary"
echo "  Output directory: $OUT"
echo "  pgmigrate deltas per collector (from /proc/vmstat):"
sed 's/^/    /' "$OUT/pgmigrate-summary.txt"
if [[ -d "$OUT/debugfs-after" ]]; then
  echo "  debugfs snapshots: $OUT/debugfs-before, $OUT/debugfs-after"
fi
[[ -s "$OUT/trace-report.txt" ]] && echo "  trace report: $OUT/trace-report.txt"
[[ -s "$OUT/perf-report.txt" ]] && echo "  perf report:  $OUT/perf-report.txt"
