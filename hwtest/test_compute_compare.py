#!/usr/bin/env python3
"""Compare vector vs matrix compute results across APIs.

Runs the compute testers (ROCm/HIP and, when present, CUDA), parses their
TFLOPS/TOPS tables and appends the results to compute-results.csv, so runs
across configurations and machines can be compared.

Each CSV row is one API at one GEMM shape, tagged with:
  - the graphics chip (device name, gfx target and compute units)
  - the machine (CPU model, CPU memory, hostname, kernel)
  - the environment (linux or wsl) and an optional label

Typical use while sweeping configurations:
    ./test_compute_compare.py --quick --label uma=8G
    ./test_compute_compare.py --quick --label uma=16G
    ./test_compute_compare.py --full  --label uma=16G
"""

import argparse
import csv
import os
import platform
import re
import subprocess
import sys
from datetime import datetime
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_CSV = "compute-results.csv"

CSV_FIELDS = [
    "timestamp",
    "label",
    "hostname",
    "environment",
    "kernel",
    "cpu",
    "cpu_mem_gib",
    "gpu_name",
    "gfx_target",
    "compute_units",
    "api",
    "quick",
    "shape",
    "m",
    "n",
    "k",
    "fp32_tflops",
    "fp16_tflops",
    "bf16_tflops",
    "int8_tops",
    "fp16_vs_fp32_pct",
    "bf16_vs_fp32_pct",
    "int8_vs_fp32_pct",
    "returncode",
    "error",
]

GIB = 1024.0 ** 3


def detect_environment():
    """Return 'wsl', 'linux' or another platform name."""
    release = platform.release().lower()
    if os.environ.get("WSL_DISTRO_NAME") or "microsoft" in release:
        return "wsl"
    if platform.system() == "Linux":
        return "linux"
    return platform.system().lower()


def detect_cpu():
    try:
        with open("/proc/cpuinfo") as fh:
            for line in fh:
                if line.startswith("model name"):
                    return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return platform.processor() or platform.machine()


def detect_cpu_mem_gib():
    try:
        with open("/proc/meminfo") as fh:
            for line in fh:
                if line.startswith("MemTotal:"):
                    return round(int(line.split()[1]) / 1024 / 1024, 1)
    except (OSError, ValueError, IndexError):
        pass
    try:
        return round(os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE") / GIB, 1)
    except (ValueError, OSError):
        return ""


# ---------------------------------------------------------------------------
# Parsing the tester output
# ---------------------------------------------------------------------------

DEVICE_RE = re.compile(r"^device:\s+(.+?)\s+\((gfx[0-9a-z]+)\),\s+(\d+)\s+CUs")
SHAPE_ROW_RE = re.compile(
    r"^\s+(\d+)x(\d+)x(\d+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s*$"
)


def to_float(text):
    if text in ("", "-", "n/a"):
        return ""
    try:
        return round(float(text.rstrip("%")), 4)
    except ValueError:
        return ""


def parse_gpu(text):
    for line in text.splitlines():
        m = DEVICE_RE.match(line)
        if m:
            return {
                "gpu_name": m.group(1).strip(),
                "gfx_target": m.group(2),
                "compute_units": int(m.group(3)),
            }
    return {"gpu_name": "", "gfx_target": "", "compute_units": ""}


def parse_compute_rows(text):
    """Return one dict per row of the GEMM sweep table."""
    rows = []
    in_table = False
    for line in text.splitlines():
        if "rocBLAS GEMM sweep" in line or "cuBLAS GEMM sweep" in line:
            in_table = True
            continue
        if not in_table:
            continue
        if line.startswith("Takeaways"):
            break
        m = SHAPE_ROW_RE.match(line)
        if not m:
            continue
        shape = f"{m.group(1)}x{m.group(2)}x{m.group(3)}"
        rows.append({
            "shape": shape,
            "m": int(m.group(1)),
            "n": int(m.group(2)),
            "k": int(m.group(3)),
            "fp32_tflops": to_float(m.group(4)),
            "fp16_tflops": to_float(m.group(5)),
            "bf16_tflops": to_float(m.group(6)),
            "int8_tops": to_float(m.group(7)),
            "fp16_vs_fp32_pct": to_float(m.group(8)),
            "bf16_vs_fp32_pct": to_float(m.group(9)),
            "int8_vs_fp32_pct": to_float(m.group(10)),
        })
    return rows


# ---------------------------------------------------------------------------
# Running the testers
# ---------------------------------------------------------------------------

def run_tester(path, quick, timeout, env):
    cmd = ["bash", str(path)]
    if quick:
        cmd.append("--quick")
    print(f"==> running {' '.join(cmd)}", flush=True)
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(path.parent),
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout + proc.stderr
    except subprocess.TimeoutExpired as exc:
        partial = exc.stdout or ""
        if isinstance(partial, bytes):
            partial = partial.decode(errors="replace")
        return 124, partial + f"\nTIMEOUT after {timeout}s\n"


# ---------------------------------------------------------------------------
# CSV handling
# ---------------------------------------------------------------------------

def open_csv(path):
    """Open the CSV for appending, keeping the header (or backing up a mismatch)."""
    exists = path.exists() and path.stat().st_size > 0
    if exists:
        with path.open(newline="") as fh:
            header = next(csv.reader(fh), [])
        if header != CSV_FIELDS:
            backup = path.with_suffix(path.suffix + f".{datetime.now():%Y%m%d-%H%M%S}.bak")
            path.replace(backup)
            print(f"warning: existing {path} had a different schema; moved to {backup}", file=sys.stderr)
            exists = False
    fh = path.open("a", newline="")
    writer = csv.DictWriter(fh, fieldnames=CSV_FIELDS, extrasaction="ignore")
    if not exists:
        writer.writeheader()
    return fh, writer


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def parse_args():
    parser = argparse.ArgumentParser(
        description="Run the compute testers and record vector vs matrix results in a CSV."
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--quick", action="store_true", help="fast small-shape run (default)")
    mode.add_argument("--full", action="store_true", help="full shape sweep (slow)")
    parser.add_argument("--label", default="", help="tag for this run/config (e.g. uma=16G)")
    parser.add_argument("--csv", default=DEFAULT_CSV, help=f"CSV file to append to (default: {DEFAULT_CSV})")
    parser.add_argument("--skip-rocm", action="store_true", help="do not run the ROCm/HIP tester")
    parser.add_argument("--skip-cuda", action="store_true", help="do not run the CUDA tester")
    parser.add_argument("--iters", type=int, default=None,
                        help="iterations per GEMM (passed as GEMM_ITERS to the testers)")
    parser.add_argument("--timeout", type=int, default=3600, help="timeout per tester in seconds")
    return parser.parse_args()


def main():
    args = parse_args()
    quick = not args.full

    env = os.environ.copy()
    if args.iters:
        env["GEMM_ITERS"] = str(args.iters)

    testers = []
    if not args.skip_rocm:
        testers.append(("rocm-hip", SCRIPT_DIR / "rocm" / "test_vector_vs_matrix.sh"))
    if not args.skip_cuda:
        testers.append(("cuda", SCRIPT_DIR / "cuda" / "test_vector_vs_matrix.sh"))

    runs = {}
    for api, path in testers:
        if not path.is_file():
            print(f"warning: {path} not found; skipping {api}", file=sys.stderr)
            continue
        runs[api] = run_tester(path, quick, args.timeout, env)

    if not runs:
        print("error: no tester was run", file=sys.stderr)
        return 1

    gpu = {"gpu_name": "", "gfx_target": "", "compute_units": ""}
    for api, (_rc, out) in runs.items():
        parsed = parse_gpu(out)
        for key, val in parsed.items():
            if not gpu[key] and val != "":
                gpu[key] = val

    base = {
        "timestamp": datetime.now().astimezone().isoformat(timespec="seconds"),
        "label": args.label,
        "hostname": platform.node(),
        "environment": detect_environment(),
        "kernel": platform.release(),
        "cpu": detect_cpu(),
        "cpu_mem_gib": detect_cpu_mem_gib(),
        **gpu,
        "quick": int(quick),
    }

    records = []
    for api, (rc, out) in runs.items():
        rows = parse_compute_rows(out)
        if rows:
            for row in rows:
                records.append({**base, **row, "api": api, "returncode": rc, "error": ""})
        else:
            first_error = next(
                (ln.strip() for ln in out.splitlines()
                 if "error" in ln.lower() or "failed" in ln.lower()),
                "no GEMM rows parsed",
            )
            records.append({**base, "api": api, "returncode": rc, "error": first_error[:300]})

    csv_path = Path(args.csv)
    fh, writer = open_csv(csv_path)
    with fh:
        writer.writerows(records)

    print()
    print(f"Recorded {len(records)} row(s) in {csv_path}")
    print(f"  hostname:    {base['hostname']}")
    print(f"  environment: {base['environment']} ({base['kernel']})")
    print(f"  cpu:         {base['cpu']} ({base['cpu_mem_gib']} GiB RAM)")
    print(f"  gpu:         {gpu['gpu_name'] or 'unknown'}"
          f"{(' (' + gpu['gfx_target'] + ', ' + str(gpu['compute_units']) + ' CUs)') if gpu['gfx_target'] else ''}")
    if args.label:
        print(f"  label:       {args.label}")

    for rec in records:
        if rec.get("error"):
            print(f"  [{rec['api']}] ERROR: {rec['error']}")
        else:
            print(f"  [{rec['api']}] {rec['shape']:>14}"
                  f"  fp32={rec.get('fp32_tflops', ''):>6}  fp16={rec.get('fp16_tflops', ''):>6}"
                  f"  bf16={rec.get('bf16_tflops', ''):>6}  int8={rec.get('int8_tops', ''):>6}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
