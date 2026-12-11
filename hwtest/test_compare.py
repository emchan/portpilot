#!/usr/bin/env python3
"""Compare GPU memory-bandwidth and compute results across APIs and machines.

The GPU vendor is detected first (nvidia-smi/rocminfo/sysfs/lspci) and only the
matching testers are run:
  bandwidth : CUDA and/or HIP memory testers, plus Vulkan when a hardware ICD
              is available                                  -> memory-results.csv
  pingpong  : host<->device migration bounce (CUDA/HIP managed memory, Vulkan
              staging copies, SYCL USM)                    -> pingpong-results.csv
  compute   : the vector-vs-matrix GEMM testers (cuBLAS/rocBLAS)
                                                            -> compute-results.csv
  all       : run all of them

Every row is tagged with the machine (CPU, RAM, hostname, kernel), the GPU
(name, gfx/sm target), the environment (linux or wsl), a timestamp and an
optional label, so sweeps across BIOS/UMA configurations or machines can be
compared.

Examples:
    ./test_compare.py bandwidth --quick --label uma=8G
    ./test_compare.py pingpong  --quick --label uma=8G
    ./test_compare.py compute   --quick --label uma=8G
    ./test_compare.py all       --quick --label uma=8G
    ./test_compare.py all       --quick --vendor nvidia
"""

import argparse
import csv
import os
import platform
import re
import shutil
import subprocess
import sys
from datetime import datetime
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
GIB = 1024.0 ** 3

MEMORY_CSV_FIELDS = [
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

COMPUTE_CSV_FIELDS = [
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

PINGPONG_CSV_FIELDS = [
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
    "mechanism",
    "size",
    "size_bytes",
    "h2d_gib_s",
    "d2h_gib_s",
    "h2d_ms",
    "d2h_ms",
    "returncode",
    "error",
]

# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------

SIZE_UNITS = {
    "B": 1,
    "KiB": 1024,
    "MiB": 1024 ** 2,
    "GiB": 1024 ** 3,
    "TiB": 1024 ** 4,
}
VALUE_RE = re.compile(r"(\d+(?:\.\d+)?)\s+(B|KiB|MiB|GiB|TiB)")
# HIP reports gfx1103, CUDA reports sm_86; accept either in the device lines.
BW_DEVICE_RE = re.compile(r"\((gfx[0-9a-z]+|sm_[0-9]+)[,)]")
COMPUTE_DEVICE_RE = re.compile(
    r"^device:\s+(.+?)\s+\((gfx[0-9a-z]+|sm_[0-9]+)\),\s+(\d+)\s+CUs"
)
COMPUTE_CAP_RE = re.compile(r"compute capability (\d+)\.(\d+)")
SHAPE_ROW_RE = re.compile(
    r"^\s+(\d+)x(\d+)x(\d+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s*$"
)
# pingpong <mechanism> <size_bytes> <h2d_gib_s> <d2h_gib_s> <h2d_ms> <d2h_ms>
PINGPONG_ROW_RE = re.compile(
    r"^pingpong\s+(\S+)\s+(\d+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$"
)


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


def _run_quiet(cmd, timeout=10):
    """Run a probe command, returning CompletedProcess or None on any error."""
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.SubprocessError):
        return None


def detect_vendors():
    """Best-effort set of GPU vendors ('amd', 'intel', 'nvidia') visible to this host.

    Running this before the testers means only the API that matches the
    installed hardware is called (CUDA on NVIDIA, HIP on AMD). nvidia-smi and
    rocminfo are authoritative when they list a GPU; sysfs/device nodes and
    lspci are fallbacks.
    """
    vendors = set()

    if os.path.exists("/proc/driver/nvidia/version") or os.path.exists("/dev/nvidiactl"):
        vendors.add("nvidia")
    if shutil.which("nvidia-smi"):
        proc = _run_quiet(["nvidia-smi", "-L"])
        if proc is not None and proc.returncode == 0 and re.search(r"^GPU \d+:", proc.stdout, re.M):
            vendors.add("nvidia")

    if os.path.exists("/dev/kfd") or os.path.isdir("/sys/module/amdgpu"):
        vendors.add("amd")
    if "amd" not in vendors and shutil.which("rocminfo"):
        proc = _run_quiet(["rocminfo"], timeout=20)
        # rocminfo exits non-zero and prints "ROCk module is NOT loaded" when
        # the amdgpu stack is absent, even though the tool itself is installed.
        if (proc is not None and proc.returncode == 0
                and "ROCk module is NOT loaded" not in proc.stdout
                and re.search(r"\bgfx[0-9a-z]+", proc.stdout)):
            vendors.add("amd")

    # Intel GPUs are driven by i915 (older) or xe (newer) in the kernel.
    if os.path.isdir("/sys/module/i915") or os.path.isdir("/sys/module/xe"):
        vendors.add("intel")

    if not vendors and shutil.which("lspci"):
        proc = _run_quiet(["lspci"], timeout=10)
        for line in (proc.stdout if proc else "").lower().splitlines():
            if not re.search(r"vga compatible|3d controller|display controller", line):
                continue
            if "nvidia" in line:
                vendors.add("nvidia")
            if "advanced micro devices" in line or "amd/ati" in line:
                vendors.add("amd")
            if "intel" in line:
                vendors.add("intel")
    return vendors


def selected_vendors(args):
    if args.vendor != "auto":
        return {args.vendor}
    # No signal at all: keep the old behaviour and let the testers decide.
    return detect_vendors() or {"amd", "nvidia"}


VULKAN_ICD_DIRS = (
    "/usr/share/vulkan/icd.d",
    "/usr/local/share/vulkan/icd.d",
    "/etc/vulkan/icd.d",
    os.path.expanduser("~/.local/share/vulkan/icd.d"),
    # User-local Mesa Dozen install (vulkan/setup_dozen.sh).
    os.path.expanduser("~/.local/share/mesa-dzn"),
)
DOZEN_MANIFEST = os.path.expanduser("~/.local/share/mesa-dzn/dzn_icd.json")
WSL_LIB_DIR = "/usr/lib/wsl/lib"
VULKAN_SOFTWARE_ICDS = ("lvp", "virtio")
# ICD filename hints per GPU vendor. dzn/d3d12 is Mesa's Direct3D 12 driver,
# which is how Windows/WSL2 can expose an NVIDIA or AMD GPU.
VULKAN_ICD_VENDOR_HINTS = {
    "nvidia": ("nvidia", "dzn", "d3d12"),
    "amd": ("radeon", "amd", "gfx"),
    "intel": ("intel", "anv"),
}


def selected_icd_manifest():
    """First explicit ICD manifest from the environment, else the local Dozen one."""
    for var in ("VK_DRIVER_FILES", "VK_ICD_FILENAMES"):
        for entry in os.environ.get(var, "").split(os.pathsep):
            if entry and os.path.isfile(entry):
                return entry
    return DOZEN_MANIFEST if os.path.isfile(DOZEN_MANIFEST) else ""


def vulkan_tester_available(vendors):
    """True when the Vulkan tester can build and reach a GPU of this vendor."""
    if not os.path.exists("/usr/include/vulkan/vulkan.h"):
        return False
    icds = []
    for directory in VULKAN_ICD_DIRS:
        try:
            icds += [name for name in os.listdir(directory) if name.endswith(".json")]
        except OSError:
            pass
    for var in ("VK_DRIVER_FILES", "VK_ICD_FILENAMES"):
        for entry in os.environ.get(var, "").split(os.pathsep):
            if entry and os.path.isfile(entry):
                icds.append(os.path.basename(entry))
    # llvmpipe/virtio are software rasterizers, not a GPU measurement.
    hardware = [
        name for name in icds
        if not any(tag in name.lower() for tag in VULKAN_SOFTWARE_ICDS)
    ]
    if not hardware:
        return False
    if not vendors:
        return True
    return any(
        any(hint in name.lower() for hint in VULKAN_ICD_VENDOR_HINTS.get(vendor, ()))
        for vendor in vendors
        for name in hardware
    )


def vulkan_runtime_env(vendors):
    """Env overrides needed to reach the GPU through a Dozen ICD.

    Dozen dlopens the WSL D3D12 libraries from /usr/lib/wsl/lib, so that
    directory has to be on LD_LIBRARY_PATH even when the tester is started
    without sourcing vulkan/setup_dozen.sh's env file.
    """
    manifest = selected_icd_manifest()
    if not manifest or "dzn" not in os.path.basename(manifest).lower():
        return {}
    env = {"VK_DRIVER_FILES": manifest, "VK_ICD_FILENAMES": manifest}
    if "MESA_D3D12_DEFAULT_ADAPTER_NAME" not in os.environ:
        if "nvidia" in vendors:
            env["MESA_D3D12_DEFAULT_ADAPTER_NAME"] = "NVIDIA"
        elif "amd" in vendors:
            env["MESA_D3D12_DEFAULT_ADAPTER_NAME"] = "AMD"
    current = os.environ.get("LD_LIBRARY_PATH", "")
    if os.path.isdir(WSL_LIB_DIR) and WSL_LIB_DIR not in current.split(os.pathsep):
        env["LD_LIBRARY_PATH"] = os.pathsep.join(filter(None, (WSL_LIB_DIR, current)))
    return env


def sycl_tester_available():
    """True when a SYCL compiler is installed (or named via SYCL_COMPILER)."""
    override = os.environ.get("SYCL_COMPILER", "")
    if override:
        return shutil.which(override) is not None
    return any(shutil.which(name) for name in ("icpx", "dpcpp"))


def base_metadata(label, quick):
    return {
        "timestamp": datetime.now().astimezone().isoformat(timespec="seconds"),
        "label": label,
        "hostname": platform.node(),
        "environment": detect_environment(),
        "kernel": platform.release(),
        "cpu": detect_cpu(),
        "cpu_mem_gib": detect_cpu_mem_gib(),
        "quick": int(quick),
    }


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


def open_csv(path, fieldnames):
    """Open the CSV for appending, keeping the header (or backing up a mismatch)."""
    exists = path.exists() and path.stat().st_size > 0
    if exists:
        with path.open(newline="") as fh:
            header = next(csv.reader(fh), [])
        if header != fieldnames:
            backup = path.with_suffix(path.suffix + f".{datetime.now():%Y%m%d-%H%M%S}.bak")
            path.replace(backup)
            print(f"warning: existing {path} had a different schema; moved to {backup}", file=sys.stderr)
            exists = False
    fh = path.open("a", newline="")
    writer = csv.DictWriter(fh, fieldnames=fieldnames, extrasaction="ignore")
    if not exists:
        writer.writeheader()
    return fh, writer


def first_error(text, default):
    return next(
        (ln.strip() for ln in text.splitlines() if "error" in ln.lower() or "failed" in ln.lower()),
        default,
    )[:300]


# ---------------------------------------------------------------------------
# Bandwidth mode (Vulkan + HIP memory testers)
# ---------------------------------------------------------------------------

def parse_gpu_name(text, api):
    for line in text.splitlines():
        if not line.startswith("device: "):
            continue
        name = line[len("device: "):]
        if api == "vulkan":
            name = re.split(r"\s+\(Vulkan ", name)[0]
        elif api == "cuda":
            name = re.split(r"\s+\((?:compute capability|sm_)", name)[0]
        else:
            name = re.split(r"\s+\(gfx", name)[0]
        return name.strip()
    return ""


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
        row = {"size_bytes": int(to_bytes(*values[0])), "size": f"{values[0][0]} {values[0][1]}"}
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
    # CUDA reports total VRAM as "device memory: <free> / <total>".
    m = re.search(
        r"device memory:\s+[^\n]*?/\s*(\d+(?:\.\d+)?)\s+(B|KiB|MiB|GiB|TiB)\s+total",
        text,
    )
    if m:
        info["dedicated_mem_gib"] = round(to_gib(*m.groups()), 3)
    section = None
    for line in text.splitlines():
        if "dedicated VRAM (" in line:
            section = "dedicated"
        elif "shared with host (" in line:
            section = "shared"
        if section is None:
            continue
        for key, pattern in (
            (f"{section}_mem_gib", r"heap \d+ = (\d+(?:\.\d+)?) (B|KiB|MiB|GiB|TiB)"),
            (f"probe_limit_{section}_gib", r"testing up to (\d+(?:\.\d+)?) (B|KiB|MiB|GiB|TiB)"),
            (f"largest_alloc_{section}_gib", r"largest single allocation: (\d+(?:\.\d+)?) (B|KiB|MiB|GiB|TiB)"),
        ):
            m = re.search(pattern, line)
            if m:
                info[key] = round(to_gib(*m.groups()), 3)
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


def run_bandwidth(args, quick, csv_path):
    vendors = selected_vendors(args)
    env = os.environ.copy()
    env.update(vulkan_runtime_env(vendors))
    if args.iters:
        env["VK_BW_ITERS"] = str(args.iters)
        env["HIP_BW_ITERS"] = str(args.iters)

    testers = []
    if not args.skip_vulkan:
        if vulkan_tester_available(vendors):
            testers.append(("vulkan", SCRIPT_DIR / "vulkan" / "memory_test_vulkan.sh"))
        else:
            print("info: Vulkan tester skipped (dev headers or hardware ICD not available)",
                  file=sys.stderr)
    if "amd" in vendors and not args.skip_hip:
        testers.append(("hip", SCRIPT_DIR / "rocm" / "memory_test_hip.sh"))
    if "nvidia" in vendors and not args.skip_cuda:
        testers.append(("cuda", SCRIPT_DIR / "cuda" / "memory_test_cuda.sh"))
    if not testers:
        print(f"error: no bandwidth tester matches the detected hardware "
              f"({', '.join(sorted(vendors)) or 'unknown'})", file=sys.stderr)
        return 1

    runs = {}
    for api, path in testers:
        if not path.is_file():
            print(f"warning: {path} not found; skipping {api}", file=sys.stderr)
            continue
        runs[api] = run_tester(path, quick, args.timeout, env)

    if not runs:
        print("error: no bandwidth tester was run", file=sys.stderr)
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
        m = BW_DEVICE_RE.search(out)
        gfx_target = gfx_target or (m.group(1) if m else "")
        if not gfx_target:
            # CUDA bandwidth output names the compute capability (e.g. 8.6).
            m = COMPUTE_CAP_RE.search(out)
            if m:
                gfx_target = f"sm_{m.group(1)}{m.group(2)}"

    # Heap sizes are machine-level: share whatever one API reported with the
    # rows of the other (HIP does not print the heap totals).
    gpu_mem = {"dedicated_mem_gib": "", "shared_mem_gib": ""}
    for api in ("vulkan", "hip", "cuda"):
        info = parsed.get(api, {})
        for key in gpu_mem:
            if not gpu_mem[key] and info.get(key):
                gpu_mem[key] = info[key]

    # Default the label to the memory configuration when it wasn't given.
    label = args.label
    if not label and (gpu_mem["dedicated_mem_gib"] or gpu_mem["shared_mem_gib"]):
        parts = []
        if gpu_mem["dedicated_mem_gib"]:
            parts.append(f"dedicated={gpu_mem['dedicated_mem_gib']}G")
        if gpu_mem["shared_mem_gib"]:
            parts.append(f"shared={gpu_mem['shared_mem_gib']}G")
        label = ",".join(parts)

    base = {**base_metadata(label, quick), "gpu_name": gpu_name, "gfx_target": gfx_target}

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
            records.append({**base, **mem, **host, "api": api, "returncode": rc,
                            "error": first_error(out, "no bandwidth rows parsed")})

    csv_path = Path(csv_path)
    fh, writer = open_csv(csv_path, MEMORY_CSV_FIELDS)
    with fh:
        writer.writerows(records)

    print()
    print(f"Recorded {len(records)} bandwidth row(s) in {csv_path}")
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


# ---------------------------------------------------------------------------
# Ping-pong mode (host <-> device migration)
# ---------------------------------------------------------------------------

def to_size_label(size_bytes):
    if size_bytes >= 1024 ** 3:
        return f"{size_bytes / 1024 ** 3:.1f} GiB"
    return f"{size_bytes / 1024 ** 2:.1f} MiB"


def parse_pingpong_rows(text):
    """Return one dict per `pingpong ...` row printed by the testers."""
    rows = []
    for line in text.splitlines():
        m = PINGPONG_ROW_RE.match(line.strip())
        if not m:
            continue
        size_bytes = int(m.group(2))
        rows.append({
            "mechanism": m.group(1),
            "size_bytes": size_bytes,
            "size": to_size_label(size_bytes),
            "h2d_gib_s": float(m.group(3)),
            "d2h_gib_s": float(m.group(4)),
            "h2d_ms": float(m.group(5)),
            "d2h_ms": float(m.group(6)),
        })
    return rows


def run_pingpong(args, quick, csv_path):
    vendors = selected_vendors(args)
    env = os.environ.copy()
    env.update(vulkan_runtime_env(vendors))
    if args.iters:
        env["PP_ITERS"] = str(args.iters)

    testers = []
    if not args.skip_vulkan and vulkan_tester_available(vendors):
        testers.append(("vulkan", SCRIPT_DIR / "pingpongtest" / "pingpong_vulkan.sh"))
    if "amd" in vendors and not args.skip_hip:
        testers.append(("hip", SCRIPT_DIR / "pingpongtest" / "pingpong_hip.sh"))
    if "nvidia" in vendors and not args.skip_cuda:
        testers.append(("cuda", SCRIPT_DIR / "pingpongtest" / "pingpong_cuda.sh"))
    if not args.skip_sycl and sycl_tester_available():
        testers.append(("sycl", SCRIPT_DIR / "pingpongtest" / "pingpong_sycl.sh"))
    if not testers:
        print(f"error: no ping-pong tester matches the detected hardware "
              f"({', '.join(sorted(vendors)) or 'unknown'})", file=sys.stderr)
        return 1

    runs = {}
    for api, path in testers:
        if not path.is_file():
            print(f"warning: {path} not found; skipping {api}", file=sys.stderr)
            continue
        runs[api] = run_tester(path, quick, args.timeout, env)

    if not runs:
        print("error: no ping-pong tester was run", file=sys.stderr)
        return 1

    gpu_name = ""
    gfx_target = ""
    for api, (_rc, out) in runs.items():
        gpu_name = gpu_name or parse_gpu_name(out, api)
        if not gfx_target:
            m = BW_DEVICE_RE.search(out)
            gfx_target = m.group(1) if m else ""

    base = {**base_metadata(args.label, quick), "gpu_name": gpu_name, "gfx_target": gfx_target}

    records = []
    for api, (rc, out) in runs.items():
        rows = parse_pingpong_rows(out)
        if rows:
            for row in rows:
                records.append({**base, **row, "api": api, "returncode": rc, "error": ""})
        else:
            records.append({**base, "api": api, "returncode": rc,
                            "error": first_error(out, "no ping-pong rows parsed")})

    csv_path = Path(csv_path)
    fh, writer = open_csv(csv_path, PINGPONG_CSV_FIELDS)
    with fh:
        writer.writerows(records)

    print()
    print(f"Recorded {len(records)} ping-pong row(s) in {csv_path}")
    print(f"  hostname:    {base['hostname']}")
    print(f"  environment: {base['environment']} ({base['kernel']})")
    print(f"  cpu:         {base['cpu']} ({base['cpu_mem_gib']} GiB RAM)")
    print(f"  gpu:         {gpu_name or 'unknown'} {('(' + gfx_target + ')') if gfx_target else ''}".rstrip())
    if base["label"]:
        print(f"  label:       {base['label']}")
    ok = [rec for rec in records if not rec.get("error")]
    best_h2d = max((rec["h2d_gib_s"] for rec in ok), default=0)
    best_d2h = max((rec["d2h_gib_s"] for rec in ok), default=0)

    def frac(value, best):
        return f" ({value / best:4.0%})" if best and value != "" else ""

    for rec in records:
        if rec.get("error"):
            print(f"  [{rec['api']}] ERROR: {rec['error']}")
        else:
            h2d = rec.get("h2d_gib_s", "")
            d2h = rec.get("d2h_gib_s", "")
            print(f"  [{rec['api']}] {rec['mechanism']:>8} {rec['size']:>10}"
                  f"  h2d={h2d:>6} GiB/s{frac(h2d, best_h2d)}"
                  f"  d2h={d2h:>6} GiB/s{frac(d2h, best_d2h)}")
    return 0


# ---------------------------------------------------------------------------
# Compute mode (vector vs matrix GEMM sweep)
# ---------------------------------------------------------------------------

def to_float(text):
    if text in ("", "-", "n/a"):
        return ""
    try:
        return round(float(text.rstrip("%")), 4)
    except ValueError:
        return ""


def parse_compute_gpu(text):
    for line in text.splitlines():
        m = COMPUTE_DEVICE_RE.match(line)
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
        rows.append({
            "shape": f"{m.group(1)}x{m.group(2)}x{m.group(3)}",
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


def run_compute(args, quick, csv_path):
    env = os.environ.copy()
    if args.iters:
        env["GEMM_ITERS"] = str(args.iters)

    vendors = selected_vendors(args)
    testers = []
    if "amd" in vendors and not args.skip_rocm:
        testers.append(("rocm-hip", SCRIPT_DIR / "rocm" / "test_vector_vs_matrix.sh"))
    if "nvidia" in vendors and not args.skip_cuda:
        testers.append(("cuda", SCRIPT_DIR / "cuda" / "test_vector_vs_matrix.sh"))
    if not testers:
        print(f"error: no compute tester matches the detected hardware "
              f"({', '.join(sorted(vendors)) or 'unknown'})", file=sys.stderr)
        return 1

    runs = {}
    for api, path in testers:
        if not path.is_file():
            print(f"warning: {path} not found; skipping {api}", file=sys.stderr)
            continue
        runs[api] = run_tester(path, quick, args.timeout, env)

    if not runs:
        print("error: no compute tester was run", file=sys.stderr)
        return 1

    gpu = {"gpu_name": "", "gfx_target": "", "compute_units": ""}
    for api, (_rc, out) in runs.items():
        for key, val in parse_compute_gpu(out).items():
            if not gpu[key] and val != "":
                gpu[key] = val

    base = {**base_metadata(args.label, quick), **gpu}

    records = []
    for api, (rc, out) in runs.items():
        rows = parse_compute_rows(out)
        if rows:
            for row in rows:
                records.append({**base, **row, "api": api, "returncode": rc, "error": ""})
        else:
            records.append({**base, "api": api, "returncode": rc,
                            "error": first_error(out, "no GEMM rows parsed")})

    csv_path = Path(csv_path)
    fh, writer = open_csv(csv_path, COMPUTE_CSV_FIELDS)
    with fh:
        writer.writerows(records)

    print()
    print(f"Recorded {len(records)} compute row(s) in {csv_path}")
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


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def parse_args():
    parser = argparse.ArgumentParser(
        description="Compare GPU memory-bandwidth and compute results, recording them in CSV files.",
        epilog="With no options it runs every test in quick mode.",
    )
    parser.add_argument("--mode", choices=["all", "bandwidth", "pingpong", "compute"],
                        default="all", help="which tests to run (default: all)")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--quick", action="store_true", help="fast small run (default)")
    mode.add_argument("--full", action="store_true", help="full sweep (slow)")
    parser.add_argument("--label", default="", help="tag for this run/config (e.g. uma=16G)")
    parser.add_argument("--memory-csv", default="memory-results.csv",
                        help="CSV for bandwidth results (default: memory-results.csv)")
    parser.add_argument("--compute-csv", default="compute-results.csv",
                        help="CSV for compute results (default: compute-results.csv)")
    parser.add_argument("--pingpong-csv", default="pingpong-results.csv",
                        help="CSV for ping-pong results (default: pingpong-results.csv)")
    parser.add_argument("--vendor", choices=["auto", "amd", "intel", "nvidia"], default="auto",
                        help="GPU vendor to test; default auto-detects and runs only the matching API")
    parser.add_argument("--skip-vulkan", action="store_true",
                        help="bandwidth/pingpong: skip the Vulkan tester")
    parser.add_argument("--skip-hip", action="store_true",
                        help="bandwidth/pingpong: skip the HIP tester")
    parser.add_argument("--skip-rocm", action="store_true", help="compute: skip the ROCm/HIP tester")
    parser.add_argument("--skip-cuda", action="store_true",
                        help="bandwidth/pingpong/compute: skip the CUDA tester")
    parser.add_argument("--skip-sycl", action="store_true",
                        help="pingpong: skip the SYCL tester")
    parser.add_argument("--iters", type=int, default=None, help="iterations per measurement")
    parser.add_argument("--timeout", type=int, default=3600, help="timeout per tester in seconds")
    return parser.parse_args()


def main():
    args = parse_args()
    quick = not args.full
    rc = 0
    if args.mode in ("all", "bandwidth"):
        rc |= run_bandwidth(args, quick, args.memory_csv)
        if args.mode == "all":
            print()
    if args.mode in ("all", "pingpong"):
        rc |= run_pingpong(args, quick, args.pingpong_csv)
        if args.mode == "all":
            print()
    if args.mode in ("all", "compute"):
        rc |= run_compute(args, quick, args.compute_csv)
    return rc


if __name__ == "__main__":
    sys.exit(main())
