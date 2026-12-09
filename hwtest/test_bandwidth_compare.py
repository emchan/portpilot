#!/usr/bin/env python3
"""Compare Vulkan and HIP memory bandwidth on this machine.

Runs memory_test_vulkan.sh and memory_test_hip.sh, parses their output and
appends the results to memory-results.csv, so runs across configurations
(e.g. different UMA frame buffer sizes) and machines can be compared.

Each CSV row is one API at one buffer size, tagged with:
  - the graphics chip (device name and gfx target)
  - the memory configuration (dedicated vs shared heap sizes and the largest
    allocation that succeeded on each)
  - the environment (linux or wsl), kernel, hostname and an optional label

Typical use while sweeping configurations:
    ./test_bandwidth_compare.py --quick --label uma=8G
    ./test_bandwidth_compare.py --quick --label uma=16G
    ./test_bandwidth_compare.py --full  --label uma=16G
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
DEFAULT_CSV = "memory-results.csv"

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
    "api",
    "quick",
    "size",
    "size_bytes",
    "dev_copy_gib_s",
    "dev_read_gib_s",
    "dev_write_gib_s",
    "dev_fill_gib_s",
    "shared_copy_gib_s",
    "shared_read_gib_s",
    "shared_write_gib_s",
    "host_read_gib_s",
    "host_write_gib_s",
    "dedicated_mem_gib",
    "shared_mem_gib",
    "largest_alloc_dedicated_gib",
    "largest_alloc_shared_gib",
    "probe_limit_dedicated_gib",
    "probe_limit_shared_gib",
    "returncode",
    "error",
]

SIZE_UNITS = {
    "B": 1,
    "KiB": 1024,
    "MiB": 1024 ** 2,
    "GiB": 1024 ** 3,
    "TiB": 1024 ** 4,
}
VALUE_RE = re.compile(r"(\d+(?:\.\d+)?)\s+(B|KiB|MiB|GiB|TiB)")
GIB = 1024.0 ** 3


def to_bytes(num, unit):
    return float(num) * SIZE_UNITS[unit]


def to_gib(num, unit):
    return to_bytes(num, unit) / GIB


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

def parse_gpu_name(text, api):
    for line in text.splitlines():
        if not line.startswith("device: "):
            continue
        name = line[len("device: "):]
        if api == "vulkan":
            name = re.split(r"\s+\(Vulkan ", name)[0]
        else:
            name = re.split(r"\s+\(gfx", name)[0]
        return name.strip()
    return ""


def parse_gfx_target(text):
    m = re.search(r"\((gfx[0-9a-z]+),", text)
    return m.group(1) if m else ""


def parse_bandwidth(text, api):
    """Return one dict per size row of the bandwidth table."""
    rows = []
    in_table = False
    names = (
        ["dev_copy", "dev_fill", "shared_copy", "shared_fill"]
        if api == "vulkan"
        else ["dev_copy", "dev_read", "dev_write", "dev_fill",
              "shared_copy", "shared_read", "shared_write"]
    )
    for line in text.splitlines():
        if line.strip().startswith("Memory bandwidth by buffer size"):
            in_table = True
            continue
        if not in_table:
            continue
        stripped = line.strip()
        if not stripped or stripped.startswith("shared-memory penalty") or stripped.startswith("host mapped"):
            in_table = False
            continue
        if stripped.startswith("size "):
            continue
        values = VALUE_RE.findall(line)
        if len(values) < 3:
            continue
        size_bytes = int(to_bytes(*values[0]))
        row = {"size_bytes": size_bytes, "size": f"{values[0][0]} {values[0][1]}"}
        for name, (num, unit) in zip(names, values[1:]):
            row[f"{name}_gib_s"] = round(to_gib(num, unit), 3)
        rows.append(row)
    return rows


def parse_memory_info(text):
    """Parse heap sizes, largest successful allocations and probe limits."""
    info = {
        "dedicated_mem_gib": "",
        "shared_mem_gib": "",
        "largest_alloc_dedicated_gib": "",
        "largest_alloc_shared_gib": "",
        "probe_limit_dedicated_gib": "",
        "probe_limit_shared_gib": "",
    }
    section = None
    for line in text.splitlines():
        if "dedicated VRAM (" in line:
            section = "dedicated"
        elif "shared with host (" in line:
            section = "shared"
        if section is None:
            continue
        m = re.search(r"heap \d+ = (\d+(?:\.\d+)?) (B|KiB|MiB|GiB|TiB)", line)
        if m:
            info[f"{section}_mem_gib"] = round(to_gib(*m.groups()), 3)
        m = re.search(r"testing up to (\d+(?:\.\d+)?) (B|KiB|MiB|GiB|TiB)", line)
        if m:
            info[f"probe_limit_{section}_gib"] = round(to_gib(*m.groups()), 3)
        m = re.search(r"largest single allocation: (\d+(?:\.\d+)?) (B|KiB|MiB|GiB|TiB)", line)
        if m:
            info[f"largest_alloc_{section}_gib"] = round(to_gib(*m.groups()), 3)
    return info


def parse_host_access(text):
    """Parse the CPU read/write bandwidth of mapped host memory."""
    out = {"host_read_gib_s": "", "host_write_gib_s": ""}
    for line in text.splitlines():
        m = re.search(r"host mapped access \([^)]*\): read ([^,]+), write (.+)", line)
        if not m:
            continue
        for key, chunk in (("host_read_gib_s", m.group(1)), ("host_write_gib_s", m.group(2))):
            v = VALUE_RE.search(chunk)
            if v:
                out[key] = round(to_gib(*v.groups()), 3)
        break
    return out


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
            cwd=str(SCRIPT_DIR),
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
        description="Run the Vulkan and HIP memory testers and record the results in a CSV."
    )
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--quick", action="store_true", help="fast single-size run (default)")
    mode.add_argument("--full", action="store_true", help="full buffer-size sweep")
    parser.add_argument("--label", default="", help="tag for this run/config (e.g. uma=16G)")
    parser.add_argument("--csv", default=DEFAULT_CSV, help=f"CSV file to append to (default: {DEFAULT_CSV})")
    parser.add_argument("--skip-vulkan", action="store_true", help="do not run the Vulkan tester")
    parser.add_argument("--skip-hip", action="store_true", help="do not run the HIP tester")
    parser.add_argument("--iters", type=int, default=None,
                        help="iterations per measurement (sets VK_BW_ITERS and HIP_BW_ITERS)")
    parser.add_argument("--timeout", type=int, default=900, help="timeout per tester in seconds")
    return parser.parse_args()


def main():
    args = parse_args()
    quick = not args.full

    env = os.environ.copy()
    if args.iters:
        env["VK_BW_ITERS"] = str(args.iters)
        env["HIP_BW_ITERS"] = str(args.iters)

    testers = []
    if not args.skip_vulkan:
        testers.append(("vulkan", SCRIPT_DIR / "vulkan" / "memory_test_vulkan.sh"))
    if not args.skip_hip:
        testers.append(("hip", SCRIPT_DIR / "rocm" / "memory_test_hip.sh"))

    runs = {}
    for api, path in testers:
        if not path.is_file():
            print(f"warning: {path} not found; skipping {api}", file=sys.stderr)
            continue
        runs[api] = run_tester(path, quick, args.timeout, env)

    if not runs:
        print("error: no tester was run", file=sys.stderr)
        return 1

    gpu_name = ""
    gfx_target = ""
    parsed = {}
    for api, (_rc, out) in runs.items():
        parsed[api] = parse_memory_info(out)
        if api == "vulkan":
            gpu_name = parse_gpu_name(out, api) or gpu_name
    for api, (_rc, out) in runs.items():
        gpu_name = gpu_name or parse_gpu_name(out, api)
        gfx_target = gfx_target or parse_gfx_target(out)

    # Heap sizes are machine-level: share whatever one API reported with the
    # rows of the other (HIP does not print the heap totals).
    gpu_mem = {"dedicated_mem_gib": "", "shared_mem_gib": ""}
    for api in ("vulkan", "hip"):
        info = parsed.get(api, {})
        for key in gpu_mem:
            if not gpu_mem[key] and info.get(key):
                gpu_mem[key] = info[key]

    # Default the label to the memory configuration when it wasn't given, so
    # sweep rows stay distinguishable (the timestamp is its own column).
    label = args.label
    if not label and (gpu_mem["dedicated_mem_gib"] or gpu_mem["shared_mem_gib"]):
        parts = []
        if gpu_mem["dedicated_mem_gib"]:
            parts.append(f"dedicated={gpu_mem['dedicated_mem_gib']}G")
        if gpu_mem["shared_mem_gib"]:
            parts.append(f"shared={gpu_mem['shared_mem_gib']}G")
        label = ",".join(parts)

    base = {
        "timestamp": datetime.now().astimezone().isoformat(timespec="seconds"),
        "label": label,
        "hostname": platform.node(),
        "environment": detect_environment(),
        "kernel": platform.release(),
        "cpu": detect_cpu(),
        "cpu_mem_gib": detect_cpu_mem_gib(),
        "gpu_name": gpu_name,
        "gfx_target": gfx_target,
        "quick": int(quick),
    }

    csv_path = Path(args.csv)
    records = []
    for api, (rc, out) in runs.items():
        mem = dict(parsed[api])
        for key, val in gpu_mem.items():
            if not mem.get(key):
                mem[key] = val
        host = parse_host_access(out)
        bw_rows = parse_bandwidth(out, api)
        if bw_rows:
            for bw in bw_rows:
                records.append({**base, **mem, **host, **bw, "api": api, "returncode": rc, "error": ""})
        else:
            first_error = next(
                (ln.strip() for ln in out.splitlines()
                 if "error" in ln.lower() or "failed" in ln.lower()),
                "no bandwidth rows parsed",
            )
            records.append({**base, **mem, **host, "api": api, "returncode": rc,
                            "error": first_error[:300]})

    fh, writer = open_csv(csv_path)
    with fh:
        writer.writerows(records)

    print()
    print(f"Recorded {len(records)} row(s) in {csv_path}")
    print(f"  hostname:    {base['hostname']}")
    print(f"  environment: {base['environment']} ({base['kernel']})")
    print(f"  cpu:         {base['cpu']} ({base['cpu_mem_gib']} GiB RAM)")
    print(f"  gpu:         {gpu_name or 'unknown'} {('(' + gfx_target + ')') if gfx_target else ''}".rstrip())
    print(f"  gpu memory:  dedicated {gpu_mem['dedicated_mem_gib'] or '?'} GiB, shared {gpu_mem['shared_mem_gib'] or '?'} GiB")
    if base["label"]:
        print(f"  label:       {base['label']}")
    for rec in records:
        if rec.get("error"):
            print(f"  [{rec['api']}] ERROR: {rec['error']}")
        else:
            print(f"  [{rec['api']}] {rec['size']:>10}  copy={rec.get('dev_copy_gib_s', ''):>7} GiB/s"
                  f"  fill={rec.get('dev_fill_gib_s', ''):>7} GiB/s"
                  f"  shared copy={rec.get('shared_copy_gib_s', ''):>7} GiB/s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
