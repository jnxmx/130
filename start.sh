#!/bin/bash
# Fail fast & sane IFS
set -Eeuo pipefail
IFS=$'\n\t'

# Capture all script output to a log file for the placeholder page
LOG_FILE="/server.log"
: > "$LOG_FILE"
exec > >(tee -a "$LOG_FILE") 2>&1

# Default venv (local container disk for fast IO; persisted via /workspace/.comfy_venv.tar.lz4)
: "${VIRTUAL_ENV:=/opt/comfyui-venv}"
export VIRTUAL_ENV

# Container script version marker
SCRIPT_VERSION="v2.3.0-cuda133-torch213"
echo "========================================================"
echo "[init] Starting container script version: $SCRIPT_VERSION"
echo "========================================================"

# Quiet noisy warnings and pip notices globally
export PYTHONWARNINGS="ignore"
export PIP_DISABLE_PIP_VERSION_CHECK="1"
export PIP_NO_COMPILE="${PIP_NO_COMPILE:-1}"
export HF_HUB_DISABLE_TELEMETRY="1"
ENABLE_RUNTIME_REPO_UPDATES="${ENABLE_RUNTIME_REPO_UPDATES:-1}"
# Keep pip/uv caches on local container disk (fast IO, pruned after installs)
export PIP_CACHE_DIR="${PIP_CACHE_DIR:-/root/.cache/pip}"
export UV_CACHE_DIR="${UV_CACHE_DIR:-/root/.cache/uv}"
mkdir -p "$PIP_CACHE_DIR" "$UV_CACHE_DIR" 2>/dev/null || true
PYTORCH_WHL_INDEX="${PYTORCH_WHL_INDEX:-https://download.pytorch.org/whl/cu132 https://download.pytorch.org/whl/cpu}"
if [[ -z "${PIP_EXTRA_INDEX_URL:-}" ]]; then
  export PIP_EXTRA_INDEX_URL="$PYTORCH_WHL_INDEX"
fi
if [[ -z "${UV_EXTRA_INDEX_URL:-}" ]]; then
  export UV_EXTRA_INDEX_URL="$PYTORCH_WHL_INDEX"
fi
export UV_INDEX_STRATEGY="${UV_INDEX_STRATEGY:-unsafe-best-match}"
# Keep pip and uv aligned with the image's runtime foundation during custom node installs.
DEFAULT_PYTHON_CONSTRAINTS="/etc/pip/constraints.txt"
if [[ -z "${PIP_CONSTRAINT:-}" && -f "$DEFAULT_PYTHON_CONSTRAINTS" ]]; then
  export PIP_CONSTRAINT="$DEFAULT_PYTHON_CONSTRAINTS"
fi
if [[ -n "${PIP_CONSTRAINT:-}" ]]; then
  export PIP_BUILD_CONSTRAINT="${PIP_BUILD_CONSTRAINT:-$PIP_CONSTRAINT}"
  export UV_CONSTRAINT="${UV_CONSTRAINT:-$PIP_CONSTRAINT}"
  export UV_BUILD_CONSTRAINT="${UV_BUILD_CONSTRAINT:-$PIP_CONSTRAINT}"
  echo "[deps] python install constraints: $PIP_CONSTRAINT"
fi
echo "[deps] extra package index: ${PIP_EXTRA_INDEX_URL:-$PYTORCH_WHL_INDEX}"

# --- Optional uv (fast installer; enabled by default) ---
MANAGER_USE_UV="${MANAGER_USE_UV:-1}"
export MANAGER_USE_UV
USE_UV="${USE_UV:-}"
if [[ -z "${USE_UV}" ]]; then
  case "$(echo "${MANAGER_USE_UV}" | tr '[:upper:]' '[:lower:]')" in
    0|false|no|off)
      USE_UV=0
      for cfg in /workspace/ComfyUI/user/__manager/config.ini /Comfy/user/__manager/config.ini; do
        if [[ -f "$cfg" ]]; then
          uv_val="$(awk -F= '/^\s*use_uv\s*=/{gsub(/[[:space:]]/,"",$2); print tolower($2); exit}' "$cfg")"
          case "$uv_val" in
            true|1|yes) USE_UV=1 ;;
          esac
          break
        fi
      done
      ;;
    *)
      USE_UV=1
      ;;
  esac
fi
if [[ "$USE_UV" == "1" ]] && ! command -v uv >/dev/null 2>&1; then
  echo "[warn] USE_UV=1 but uv not found; falling back to pip"
  USE_UV=0
fi
export USE_UV

# --- Nightly ComfyUI update policy (disabled by default -> stable) ---
NIGHTLY_COMFYUI="${NIGHTLY_COMFYUI:-${COMFYUI_NIGHTLY:-${USE_NIGHTLY:-0}}}"
case "$(echo "${NIGHTLY_COMFYUI}" | tr '[:upper:]' '[:lower:]')" in
  1|true|yes|on) NIGHTLY_COMFYUI=1 ;;
  *) NIGHTLY_COMFYUI=0 ;;
esac
export NIGHTLY_COMFYUI
if [[ "$NIGHTLY_COMFYUI" == "1" ]]; then
  echo "[comfyui] nightly update policy enabled (NIGHTLY_COMFYUI=1)"
else
  echo "[comfyui] stable update policy enabled by default (NIGHTLY_COMFYUI=0)"
fi

uv_link_mode_for_python() {
  local py="$1"
  local py_dir cache_dir py_dev cache_dev
  py_dir="$(dirname "$(dirname "$py")")"
  [[ -d "$py_dir" ]] || py_dir="$VIRTUAL_ENV"
  cache_dir="${UV_CACHE_DIR:-/root/.cache/uv}"
  mkdir -p "$cache_dir" 2>/dev/null || true
  py_dev="$(stat -c '%d' "$py_dir" 2>/dev/null || true)"
  cache_dev="$(stat -c '%d' "$cache_dir" 2>/dev/null || true)"
  if [[ -n "$py_dev" && -n "$cache_dev" && "$py_dev" == "$cache_dev" ]]; then
    echo "hardlink"
  else
    echo "copy"
  fi
}

pip_install() {
  local py="$1"
  shift
  local constraint_args=()
  if [[ -n "${PIP_CONSTRAINT:-}" ]]; then
    constraint_args=(--constraint "$PIP_CONSTRAINT")
  fi
  if [[ "$USE_UV" == "1" ]]; then
    local link_mode
    link_mode="$(uv_link_mode_for_python "$py")"
    if UV_LINK_MODE="$link_mode" uv pip install --python "$py" "${constraint_args[@]}" "$@"; then
      return 0
    fi
    echo "[deps][warn] uv pip install failed; falling back to pip..."
  fi
  "$py" -m pip install "${constraint_args[@]}" "$@"
}

pip_install_requirements() {
  local py="$1"
  local req="$2"
  shift 2
  pip_install "$py" -r "$req" "$@"
}

install_comfyui_core_requirements() {
  local py="$1"
  local req="$2"
  shift 2

  local constraint_args=()
  if [[ -n "${PIP_CONSTRAINT:-}" ]]; then
    constraint_args=(--constraint "$PIP_CONSTRAINT")
  fi

  # Filter out system CUDA 13 PyTorch/SageAttention stack packages already preinstalled in the image
  local filtered_req
  filtered_req="$(mktemp /tmp/comfy_core_req.XXXXXX.txt)"
  grep -v -E '^\s*(torch|torchvision|torchaudio|nvidia-|triton|sageattention)\b' "$req" > "$filtered_req" || true

  local use_uv_core="${RUNTIME_USE_UV:-1}"
  if [[ "$use_uv_core" == "1" ]] && command -v uv >/dev/null 2>&1; then
    local link_mode
    link_mode="$(uv_link_mode_for_python "$py")"

    # Dry-run guard: ensure uv does not attempt to resolve or change torch/CUDA ecosystem packages
    local dry_run_out=""
    dry_run_out="$(UV_LINK_MODE="$link_mode" UV_CONCURRENT_DOWNLOADS=16 uv pip install --python "$py" "${constraint_args[@]}" --dry-run -r "$filtered_req" 2>&1 || true)"

    if echo "$dry_run_out" | grep -qE '^\s*(\+|\~|\-)\s*(torch|torchvision|torchaudio|nvidia-|triton|onnxruntime|xformers|bitsandbytes|torchcodec|sageattention)\b'; then
      echo "[deps][warn] uv dry-run detected torch/CUDA ecosystem package in plan; falling back to pip to preserve system torch"
    else
      echo "[deps] installing ComfyUI core requirements via uv (parallel downloads, link_mode=$link_mode)..."
      if env UV_LINK_MODE="$link_mode" UV_CONCURRENT_DOWNLOADS=16 UV_EXTRA_INDEX_URL="" PIP_EXTRA_INDEX_URL="" \
          uv pip install --python "$py" "${constraint_args[@]}" -r "$filtered_req" "$@"; then
        rm -f "$filtered_req"
        echo "[deps] ComfyUI core requirements installed via uv."
        return 0
      fi
      echo "[deps][warn] uv install failed; falling back to pip..."
    fi
  fi

  # Fallback: standard pip install using filtered requirements while keeping PyTorch extra index for constraint resolution
  local rc=0
  "$py" -m pip install "${constraint_args[@]}" -r "$filtered_req" "$@" || rc=$?
  rm -f "$filtered_req"
  return "$rc"
}

run_with_manager_pip_env() {
  PIP_NO_COMPILE=1 "$@"
}

COMFY_IMAGE_SYNC_MARKER_NAME=".image_baked_core_head"
COMFY_IMAGE_SYNC_MANIFEST_NAME=".image_baked_core_files.txt"

current_image_comfy_head() {
  git -C /Comfy rev-parse HEAD 2>/dev/null || true
}

comfy_image_sync_marker_path() {
  printf '%s\n' "$1/$COMFY_IMAGE_SYNC_MARKER_NAME"
}

comfy_image_sync_manifest_path() {
  printf '%s\n' "$1/$COMFY_IMAGE_SYNC_MANIFEST_NAME"
}

write_comfy_image_sync_marker() {
  local root="$1"
  local head="$2"
  [[ -n "$head" ]] || return 0
  printf '%s\n' "$head" > "$(comfy_image_sync_marker_path "$root")"
}

refresh_comfy_image_sync_manifest() {
  local root="$1"
  [[ -d "$root/.git" ]] || return 0
  COMFY_SYNC_ROOT="$root" COMFY_SYNC_MANIFEST="$(comfy_image_sync_manifest_path "$root")" python3 - <<'PY' || true
from pathlib import Path
import os
import subprocess

root = Path(os.environ["COMFY_SYNC_ROOT"])
manifest_path = Path(os.environ["COMFY_SYNC_MANIFEST"])
try:
    output = subprocess.check_output(
        ["git", "-c", "safe.directory=*", "-C", str(root), "ls-files", "-z"],
        stderr=subprocess.DEVNULL
    )
    tracked = sorted(
        entry.decode("utf-8")
        for entry in output.split(b"\x00")
        if entry
    )
    manifest_path.write_text("".join(f"{entry}\n" for entry in tracked), encoding="utf-8")
except Exception:
    pass
PY
}

sync_image_baked_comfy_core() {
  local source_root="/Comfy"
  local target_root="/workspace/ComfyUI"
  local image_head=""
  local synced_head=""

  if [[ "${SYNC_IMAGE_BAKED_COMFY_CORE:-0}" != "1" ]]; then
    echo "[core] image-baked ComfyUI core sync disabled; keeping persisted workspace copy"
    return 0
  fi

  if [[ ! -d "$source_root/.git" || ! -d "$target_root" ]]; then
    return 0
  fi

  image_head="$(current_image_comfy_head)"
  if [[ -z "$image_head" ]]; then
    echo "[core][warn] failed to determine image-baked ComfyUI head; skipping core sync"
    return 0
  fi

  synced_head="$(tr -d '\r\n' < "$(comfy_image_sync_marker_path "$target_root")" 2>/dev/null || true)"
  if [[ "$synced_head" == "$image_head" ]]; then
    echo "[core] image-baked ComfyUI core already synced ($image_head)"
    return 0
  fi

  echo "STAGE: Syncing image-baked ComfyUI core"
  echo "[core] syncing tracked ComfyUI files from image head $image_head into persisted workspace"
  if IMAGE_COMFY_SOURCE="$source_root" WORKSPACE_COMFY_TARGET="$target_root" COMFY_SYNC_MANIFEST="$(comfy_image_sync_manifest_path "$target_root")" python - <<'PY'
from pathlib import Path
import os
import shutil
import subprocess

source_root = Path(os.environ["IMAGE_COMFY_SOURCE"])
target_root = Path(os.environ["WORKSPACE_COMFY_TARGET"])
manifest_path = Path(os.environ["COMFY_SYNC_MANIFEST"])


def tracked_files(root: Path) -> set[str]:
    output = subprocess.check_output(["git", "-C", str(root), "ls-files", "-z"])
    return {
        entry.decode("utf-8")
        for entry in output.split(b"\x00")
        if entry
    }


source_files = tracked_files(source_root)
copied = 0
for relative_path in sorted(source_files):
    source_path = source_root / relative_path
    target_path = target_root / relative_path
    target_path.parent.mkdir(parents=True, exist_ok=True)
    if target_path.exists() and target_path.is_dir():
        shutil.rmtree(target_path)
    shutil.copy2(source_path, target_path)
    copied += 1

removed = 0
if manifest_path.exists():
    target_files = {
        line.strip()
        for line in manifest_path.read_text(encoding="utf-8").splitlines()
        if line.strip()
    }
else:
    try:
        target_files = tracked_files(target_root)
    except Exception:
        target_files = set()

for relative_path in sorted(target_files - source_files):
    target_path = target_root / relative_path
    try:
        target_path.unlink()
        removed += 1
    except FileNotFoundError:
        pass

manifest_path.write_text(
    "".join(f"{relative_path}\n" for relative_path in sorted(source_files)),
    encoding="utf-8",
)
print(f"[core] copied {copied} tracked files; removed {removed} stale tracked files")
PY
  then
    write_comfy_image_sync_marker "$target_root" "$image_head"
    echo "[core] synced image-baked ComfyUI core to $image_head"
  else
    echo "[core][warn] failed to sync image-baked ComfyUI core; keeping persisted workspace copy"
  fi
}

# --- Sanitize COMFYUI_BACKUP: must be exactly owner/repo; otherwise unset ---
if [[ -n "${COMFYUI_BACKUP-}" ]]; then
  _cb="${COMFYUI_BACKUP//[[:space:]]/}"
  if [[ "$_cb" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    COMFYUI_BACKUP="$_cb"
  else
    echo "[WARN] COMFYUI_BACKUP invalid ('${COMFYUI_BACKUP}'); unsetting."
    unset COMFYUI_BACKUP
  fi
fi

# --- CPU preflight helpers ---
check_cpu_overload() {
  local idle=""
  if command -v mpstat >/dev/null 2>&1; then
    idle="$(mpstat 1 1 | awk '/Average/ {print $NF}' | tail -n 1 | tr ',' '.' | cut -d. -f1)"
  elif command -v vmstat >/dev/null 2>&1; then
    idle="$(vmstat 1 2 | tail -1 | awk '{print $15}')"
  fi
  if [[ -z "${idle:-}" || ! "$idle" =~ ^[0-9]+$ ]]; then
    idle=0
  fi
  [[ "$idle" -lt 5 ]]
}

compute_stable_pin_cores() {
  local max_stable="${CPU_STABLE_CORE_MAX:-71}"
  local cpu_count
  local max_idx
  local upper

  if [[ ! "$max_stable" =~ ^[0-9]+$ ]]; then
    max_stable=71
  fi

  cpu_count="$(nproc 2>/dev/null || echo 0)"
  if [[ ! "$cpu_count" =~ ^[0-9]+$ || "$cpu_count" -le 0 ]]; then
    echo "0-$max_stable"
    return
  fi

  max_idx=$((cpu_count - 1))
  upper=$max_idx
  if [[ "$max_stable" =~ ^[0-9]+$ && "$max_stable" -lt "$upper" ]]; then
    upper=$max_stable
  fi
  if [[ "$upper" -le 0 ]]; then
    echo "0"
  else
    echo "0-$upper"
  fi
}

# --- CUDA preflight helper (returns JSON; exit 0 only when CUDA is usable) ---
cuda_probe_json() {
  python - <<'PY'
import json

result = {
    "ok": False,
    "torch_version": None,
    "torch_cuda": None,
    "cuda_available": False,
    "device_index": None,
    "device_name": None,
    "error": None,
}

try:
    import torch
    result["torch_version"] = getattr(torch, "__version__", None)
    result["torch_cuda"] = getattr(torch.version, "cuda", None)
    result["cuda_available"] = bool(torch.cuda.is_available())
    if result["cuda_available"]:
        idx = torch.cuda.current_device()
        result["device_index"] = int(idx)
        result["device_name"] = str(torch.cuda.get_device_name(idx))
        torch.cuda.mem_get_info(idx)
        probe_tensor = torch.zeros(1, device=f"cuda:{idx}")
        torch.cuda.synchronize(idx)
        del probe_tensor
        result["ok"] = True
    else:
        result["error"] = "torch.cuda.is_available() returned False"
except Exception as exc:
    msg = str(exc).replace("\n", " ").strip()
    result["error"] = f"{type(exc).__name__}: {msg}"

print(json.dumps(result, ensure_ascii=False))
raise SystemExit(0 if result["ok"] else 1)
PY
}

# --- Host GPU overload preflight helper (non-blocking warning; always exits 0) ---
gpu_overload_probe_json() {
  python3 - <<'PY'
import json
import os
import subprocess
import time

def _is_truthy(val) -> bool:
    return str(val or "").strip().lower() in {"1", "true", "yes", "on"}

def _parse_float(raw):
    text = str(raw or "").strip()
    if not text or text.upper() in {"N/A", "[N/A]", "NOT SUPPORTED", "[NOT SUPPORTED]"}:
        return None
    try:
        return float(text)
    except ValueError:
        return None

def _parse_int(raw):
    val = _parse_float(raw)
    return int(round(val)) if val is not None else None

result = {
    "status": "ok",
    "overloaded": False,
    "gpu_index": 0,
    "gpu_name": None,
    "gpu_util_avg": 0,
    "gpu_util_min": 0,
    "gpu_util_max": 0,
    "mem_util_avg": 0,
    "memory_used_mib": 0,
    "memory_total_mib": 0,
    "container_vram_mib": 0,
    "external_vram_mib": 0,
    "container_sm_util": 0,
    "power_draw_w": None,
    "power_limit_w": None,
    "temp_c": None,
    "pstate": None,
    "reason": None,
}

if _is_truthy(os.environ.get("SKIP_GPU_OVERLOAD_CHECK")):
    result["reason"] = "SKIP_GPU_OVERLOAD_CHECK enabled"
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

if _is_truthy(os.environ.get("FORCE_GPU_OVERLOAD")):
    result.update({
        "status": "gpu_overload",
        "overloaded": True,
        "gpu_name": "NVIDIA GeForce RTX 5090",
        "gpu_util_avg": 100,
        "gpu_util_min": 100,
        "gpu_util_max": 100,
        "mem_util_avg": 0,
        "memory_used_mib": 1548,
        "memory_total_mib": 32607,
        "container_vram_mib": 0,
        "external_vram_mib": 1548,
        "container_sm_util": 0,
        "power_draw_w": 400.0,
        "power_limit_w": 400.0,
        "temp_c": 63,
        "pstate": "P1",
        "reason": "FORCE_GPU_OVERLOAD enabled",
    })
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

samples = []
query_fields = (
    "index,name,utilization.gpu,utilization.memory,"
    "memory.used,memory.total,power.draw,power.limit,temperature.gpu,pstate"
)
for sample_idx in range(3):
    try:
        out = subprocess.check_output(
            ["nvidia-smi", f"--query-gpu={query_fields}", "--format=csv,noheader,nounits"],
            stderr=subprocess.DEVNULL,
            text=True,
            timeout=4,
        )
        rows = [line.strip() for line in out.splitlines() if line.strip()]
        if rows:
            parts = [p.strip() for p in rows[0].split(",")]
            if len(parts) >= 10:
                samples.append({
                    "index": _parse_int(parts[0]) or 0,
                    "name": parts[1] or None,
                    "gpu_util": _parse_int(parts[2]),
                    "mem_util": _parse_int(parts[3]),
                    "mem_used": _parse_int(parts[4]),
                    "mem_total": _parse_int(parts[5]),
                    "power_draw": _parse_float(parts[6]),
                    "power_limit": _parse_float(parts[7]),
                    "temp": _parse_int(parts[8]),
                    "pstate": parts[9] or None,
                })
    except Exception as exc:
        if not result["reason"]:
            result["reason"] = f"nvidia-smi query error: {exc}"
    if sample_idx < 2:
        time.sleep(0.4)

if not samples:
    if not result["reason"]:
        result["reason"] = "nvidia-smi returned no GPU samples"
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

gpu_utils = [s["gpu_util"] for s in samples if s["gpu_util"] is not None]
mem_utils = [s["mem_util"] for s in samples if s["mem_util"] is not None]
mem_useds = [s["mem_used"] for s in samples if s["mem_used"] is not None]
mem_totals = [s["mem_total"] for s in samples if s["mem_total"] is not None]
power_draws = [s["power_draw"] for s in samples if s["power_draw"] is not None]
power_limits = [s["power_limit"] for s in samples if s["power_limit"] is not None]
temps = [s["temp"] for s in samples if s["temp"] is not None]

last = samples[-1]
result["gpu_index"] = last["index"]
result["gpu_name"] = last["name"]
result["pstate"] = last["pstate"]
if gpu_utils:
    result["gpu_util_avg"] = int(round(sum(gpu_utils) / len(gpu_utils)))
    result["gpu_util_min"] = min(gpu_utils)
    result["gpu_util_max"] = max(gpu_utils)
if mem_utils:
    result["mem_util_avg"] = int(round(sum(mem_utils) / len(mem_utils)))
if mem_useds:
    result["memory_used_mib"] = max(mem_useds)
if mem_totals:
    result["memory_total_mib"] = max(mem_totals)
if power_draws:
    result["power_draw_w"] = round(sum(power_draws) / len(power_draws), 1)
if power_limits:
    result["power_limit_w"] = round(power_limits[-1], 1)
if temps:
    result["temp_c"] = max(temps)

container_vram = 0
try:
    apps_out = subprocess.check_output(
        ["nvidia-smi", "--query-compute-apps=pid,used_memory", "--format=csv,noheader,nounits"],
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=4,
    )
    for line in apps_out.splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) < 2:
            continue
        pid = _parse_int(parts[0])
        vram = _parse_int(parts[1]) or 0
        if pid and os.path.exists(f"/proc/{pid}"):
            container_vram += vram
except Exception:
    pass

result["container_vram_mib"] = container_vram
result["external_vram_mib"] = max(0, result["memory_used_mib"] - container_vram)

container_sm = 0
try:
    pmon_out = subprocess.check_output(
        ["nvidia-smi", "pmon", "-c", "1"],
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=4,
    )
    for line in pmon_out.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        cols = stripped.split()
        if len(cols) >= 4:
            pid = _parse_int(cols[1])
            sm = _parse_int(cols[3])
            if pid and sm is not None and os.path.exists(f"/proc/{pid}"):
                container_sm += sm
except Exception:
    pass

result["container_sm_util"] = container_sm

reasons = []
if container_sm == 0:
    if result["gpu_util_avg"] >= 50 or result["gpu_util_min"] >= 35:
        reasons.append(f"external GPU utilization avg={result['gpu_util_avg']}% (min={result['gpu_util_min']}%)")
    if result["external_vram_mib"] >= 2048:
        reasons.append(f"external host process occupies {result['external_vram_mib']} MiB VRAM")

if reasons:
    result["status"] = "gpu_overload"
    result["overloaded"] = True
    result["reason"] = "; ".join(reasons)
else:
    result["reason"] = "GPU load within normal startup bounds"

print(json.dumps(result, ensure_ascii=False))
raise SystemExit(0)
PY
}

# --- Host GPU performance & throttle preflight helper ---
# Runs a tiny ~0.2s GEMM + nvidia-smi clock/power-cap check to detect
# hardware/host-throttled GPUs (e.g. stuck SW Power Cap / low TFLOPS).
# Always exits 0 (non-blocking) and emits one compact JSON line.
gpu_perf_probe_json() {
  python - <<'PY'
import json
import os
import subprocess
import threading
import time

THROTTLE_BITS = (
    (0x1, "GpuIdle"),
    (0x2, "ApplicationsClocksSetting"),
    (0x4, "SwPowerCap"),
    (0x8, "HwSlowdown"),
    (0x10, "SyncBoost"),
    (0x20, "SwThermalSlowdown"),
    (0x40, "HwThermalSlowdown"),
    (0x80, "HwPowerBrakeSlowdown"),
    (0x100, "DisplayClockSetting"),
)
BAD_THROTTLE_REASONS = {
    "SwPowerCap",
    "HwSlowdown",
    "SwThermalSlowdown",
    "HwThermalSlowdown",
    "HwPowerBrakeSlowdown",
}
EXPECTED_BF16_TFLOPS = (
    ("RTX 5090", 240.0),
    ("RTX 5080", 100.0),
    ("RTX 5070 Ti", 80.0),
    ("RTX 5070", 55.0),
    ("RTX PRO 6000", 220.0),
    ("RTX PRO 4000", 70.0),
    ("RTX 4090", 145.0),
    ("RTX 4080 SUPER", 85.0),
    ("RTX 4080", 80.0),
    ("RTX 4070 Ti SUPER", 70.0),
    ("RTX 4070 Ti", 65.0),
    ("RTX 4070", 48.0),
    ("RTX 3090", 58.0),
    ("RTX 3080", 48.0),
    ("RTX 6000 Ada", 155.0),
    ("RTX 5000 Ada", 105.0),
    ("RTX 4000 Ada", 50.0),
    ("RTX 2000 Ada", 22.0),
    ("L40S", 155.0),
    ("L40", 145.0),
    ("L4", 50.0),
    ("H200", 450.0),
    ("H100", 420.0),
    ("B200", 650.0),
    ("A100", 220.0),
    ("A40", 115.0),
    ("RTX A6000", 115.0),
    ("RTX A5000", 85.0),
    ("RTX A4500", 72.0),
    ("RTX A4000", 58.0),
)

def _is_truthy(val) -> bool:
    return str(val or "").strip().lower() in {"1", "true", "yes", "on"}

def _parse_float(raw):
    text = str(raw or "").strip()
    if not text or text.upper() in {"N/A", "[N/A]", "NOT SUPPORTED", "[NOT SUPPORTED]"}:
        return None
    try:
        return float(text)
    except ValueError:
        return None

def _parse_int(raw):
    val = _parse_float(raw)
    return int(round(val)) if val is not None else None

def _decode_throttle_mask(raw):
    text = str(raw or "").strip()
    if not text or text.upper() in {"N/A", "[N/A]", "NOT SUPPORTED", "[NOT SUPPORTED]"}:
        return []
    try:
        mask = int(text, 16) if text.lower().startswith("0x") else int(text)
    except ValueError:
        return []
    return [name for bit, name in THROTTLE_BITS if mask & bit]

def _lookup_expected_tflops(gpu_name):
    if not gpu_name:
        return None
    upper_name = gpu_name.upper()
    for needle, baseline in EXPECTED_BF16_TFLOPS:
        if needle.upper() in upper_name:
            return baseline
    return None

def _query_smi():
    fields = (
        "name,clocks.current.sm,clocks.max.sm,power.draw,power.limit,"
        "temperature.gpu,pstate,clocks_event_reasons.active,utilization.gpu"
    )
    out = subprocess.check_output(
        ["nvidia-smi", f"--query-gpu={fields}", "--format=csv,noheader,nounits"],
        stderr=subprocess.DEVNULL,
        text=True,
        timeout=4,
    )
    rows = [line.strip() for line in out.splitlines() if line.strip()]
    if not rows:
        return None
    parts = [p.strip() for p in rows[0].split(",")]
    if len(parts) < 9:
        return None
    return {
        "name": parts[0] or None,
        "sm_clock_mhz": _parse_int(parts[1]),
        "max_sm_clock_mhz": _parse_int(parts[2]),
        "power_draw_w": _parse_float(parts[3]),
        "power_limit_w": _parse_float(parts[4]),
        "temp_c": _parse_int(parts[5]),
        "pstate": parts[6] or None,
        "throttle_reasons": _decode_throttle_mask(parts[7]),
        "gpu_util": _parse_int(parts[8]) or 0,
    }

result = {
    "status": "ok",
    "throttled": False,
    "gpu_name": None,
    "dtype": None,
    "gemm_size": None,
    "measured_tflops": None,
    "expected_tflops": None,
    "compute_pct": None,
    "sm_clock_mhz": None,
    "max_sm_clock_mhz": None,
    "sm_clock_pct": None,
    "idle_sm_clock_mhz": None,
    "idle_power_draw_w": None,
    "idle_throttle_reasons": [],
    "power_draw_w": None,
    "power_limit_w": None,
    "temp_c": None,
    "pstate": None,
    "load_throttle_reasons": [],
    "reasons": [],
    "reason": None,
}

if _is_truthy(os.environ.get("SKIP_GPU_PERF_CHECK")):
    result["status"] = "skipped"
    result["reason"] = "SKIP_GPU_PERF_CHECK enabled"
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

if _is_truthy(os.environ.get("FORCE_GPU_THROTTLE")):
    result.update({
        "status": "gpu_throttled",
        "throttled": True,
        "gpu_name": "NVIDIA GeForce RTX 5090",
        "dtype": "bf16",
        "gemm_size": 8192,
        "measured_tflops": 54.6,
        "expected_tflops": 190.0,
        "compute_pct": 29,
        "sm_clock_mhz": 1147,
        "max_sm_clock_mhz": 3090,
        "sm_clock_pct": 37,
        "idle_sm_clock_mhz": 180,
        "idle_power_draw_w": 56.2,
        "idle_throttle_reasons": ["SwPowerCap"],
        "power_draw_w": 172.8,
        "power_limit_w": 500.0,
        "temp_c": 42,
        "pstate": "P1",
        "load_throttle_reasons": ["SwPowerCap"],
        "reasons": [
            "compute performance is 29% of normal (54.6 vs ~190.0 TFLOPS bf16)",
            "stuck throttle flags at idle (SwPowerCap)",
            "SM clock clamped to 1147/3090 MHz (37%) under load (SwPowerCap)",
        ],
        "reason": "compute performance is 29% of normal (54.6 vs ~190.0 TFLOPS bf16); stuck throttle flags at idle (SwPowerCap); SM clock clamped to 1147/3090 MHz (37%) under load (SwPowerCap)",
    })
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

try:
    idle = _query_smi()
except Exception:
    idle = None

if idle:
    result["gpu_name"] = idle["name"]
    result["idle_sm_clock_mhz"] = idle["sm_clock_mhz"]
    result["max_sm_clock_mhz"] = idle["max_sm_clock_mhz"]
    result["idle_power_draw_w"] = round(idle["power_draw_w"], 1) if idle["power_draw_w"] is not None else None
    result["power_limit_w"] = round(idle["power_limit_w"], 1) if idle["power_limit_w"] is not None else None
    result["idle_throttle_reasons"] = idle["throttle_reasons"]
    result["sm_clock_mhz"] = idle["sm_clock_mhz"]
    result["power_draw_w"] = result["idle_power_draw_w"]
    result["temp_c"] = idle["temp_c"]
    result["pstate"] = idle["pstate"]

try:
    import torch
    if not torch.cuda.is_available():
        result["reason"] = "torch.cuda.is_available() is False"
        print(json.dumps(result, ensure_ascii=False))
        raise SystemExit(0)

    if not result["gpu_name"]:
        result["gpu_name"] = torch.cuda.get_device_name(0)

    cc_major, _ = torch.cuda.get_device_capability(0)
    dtype = torch.bfloat16 if cc_major >= 8 else torch.float16
    result["dtype"] = "bf16" if dtype == torch.bfloat16 else "fp16"

    free_bytes, _ = torch.cuda.mem_get_info(0)
    n = 8192 if free_bytes >= 600 * 1024 * 1024 else 4096
    result["gemm_size"] = n

    x = y = z = None
    load_samples = []
    stop_event = threading.Event()

    def _sample_loop():
        while not stop_event.is_set():
            try:
                s = _query_smi()
                if s:
                    load_samples.append(s)
            except Exception:
                pass
            stop_event.wait(0.05)

    try:
        x = torch.randn(n, n, device="cuda", dtype=dtype)
        y = torch.randn(n, n, device="cuda", dtype=dtype)
        monitor = threading.Thread(target=_sample_loop, daemon=True)
        monitor.start()
        try:
            for _ in range(3):
                z = torch.matmul(x, y)
            torch.cuda.synchronize()
            iters = 12
            t0 = time.perf_counter()
            for _ in range(iters):
                z = torch.matmul(x, y)
            torch.cuda.synchronize()
            dt = time.perf_counter() - t0
        finally:
            stop_event.set()
            monitor.join(timeout=1.0)

        if dt > 0:
            tflops = (iters * 2 * (n ** 3)) / dt / 1e12
            result["measured_tflops"] = round(tflops, 1)
    finally:
        del x, y, z
        torch.cuda.empty_cache()

    if load_samples:
        best = max(
            load_samples,
            key=lambda s: (s.get("gpu_util") or 0, s.get("power_draw_w") or 0.0, s.get("sm_clock_mhz") or 0),
        )
        result["sm_clock_mhz"] = best["sm_clock_mhz"]
        result["max_sm_clock_mhz"] = best["max_sm_clock_mhz"] or result["max_sm_clock_mhz"]
        result["power_draw_w"] = round(best["power_draw_w"], 1) if best["power_draw_w"] is not None else result["power_draw_w"]
        result["power_limit_w"] = round(best["power_limit_w"], 1) if best["power_limit_w"] is not None else result["power_limit_w"]
        result["temp_c"] = best["temp_c"] if best["temp_c"] is not None else result["temp_c"]
        result["pstate"] = best["pstate"] or result["pstate"]
        result["load_throttle_reasons"] = best["throttle_reasons"]
except Exception as exc:
    result["reason"] = f"gpu perf probe error: {exc}"
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

expected = _lookup_expected_tflops(result["gpu_name"])
result["expected_tflops"] = expected
if expected and result["measured_tflops"] is not None:
    result["compute_pct"] = int(round((result["measured_tflops"] / expected) * 100.0))

if result["sm_clock_mhz"] is not None and result["max_sm_clock_mhz"]:
    result["sm_clock_pct"] = int(round((result["sm_clock_mhz"] / result["max_sm_clock_mhz"]) * 100.0))

reasons = []
if result["compute_pct"] is not None and result["compute_pct"] < 65:
    reasons.append(
        f"compute performance is {result['compute_pct']}% of normal "
        f"({result['measured_tflops']} vs ~{expected} TFLOPS {result['dtype']})"
    )

idle_bad = [r for r in result["idle_throttle_reasons"] if r in BAD_THROTTLE_REASONS]
if idle_bad and (result["compute_pct"] is None or result["compute_pct"] < 85):
    reasons.append(f"stuck throttle flags at idle ({', '.join(idle_bad)})")

load_bad = [r for r in result["load_throttle_reasons"] if r in BAD_THROTTLE_REASONS]
if (
    result["sm_clock_pct"] is not None
    and result["sm_clock_pct"] < 60
    and load_bad
    and (result["compute_pct"] is None or result["compute_pct"] < 85)
):
    reasons.append(
        f"SM clock clamped to {result['sm_clock_mhz']}/{result['max_sm_clock_mhz']} MHz "
        f"({result['sm_clock_pct']}%) under load ({', '.join(load_bad)})"
    )

result["reasons"] = reasons
if reasons:
    result["status"] = "gpu_throttled"
    result["throttled"] = True
    result["reason"] = "; ".join(reasons)
else:
    result["reason"] = "GPU compute performance within normal range"

print(json.dumps(result, ensure_ascii=False))
raise SystemExit(0)
PY
}

# --- Workspace volume preflight helper ---
# Returns JSON with status:
#   - "no_volume"     (exit 2): /workspace is not mounted (sits on root container overlay /)
#   - "global_volume" (exit 0): RunPod Global Volume detected at /workspace or /workspace-global
#   - "volume_disk"   (exit 0): normal Pod Volume Disk or regional Network Volume mounted at /workspace
volume_probe_json() {
  python - <<'PY'
import json
import os
import stat

forced = (os.environ.get("FORCE_VOLUME_STATE") or "").strip().lower()
skip = (os.environ.get("SKIP_VOLUME_CHECK") or "").strip().lower() in {"1", "true", "yes", "on"}

result = {
    "status": "volume_disk",
    "mounted": False,
    "global_volume": False,
    "xfs": False,
    "mountpoint": "/workspace",
    "source": None,
    "fstype": None,
    "options": None,
    "total_gb": None,
    "reason": None,
}

if skip:
    result["mounted"] = True
    result["reason"] = "SKIP_VOLUME_CHECK enabled"
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(0)

if forced in {"no_volume", "global_volume", "volume_disk", "xfs"}:
    result["status"] = "volume_disk" if forced == "xfs" else forced
    result["mounted"] = forced != "no_volume"
    result["global_volume"] = forced == "global_volume"
    if forced == "xfs":
        result["fstype"] = "xfs"
        result["xfs"] = True
    result["reason"] = f"FORCE_VOLUME_STATE={forced}"
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(2 if forced == "no_volume" else 0)

os.makedirs("/workspace", exist_ok=True)

mounts = {}
try:
    with open("/proc/mounts", "r", encoding="utf-8", errors="ignore") as fh:
        for raw_line in fh:
            parts = raw_line.split()
            if len(parts) >= 4:
                src, mnt, fstype, opts = parts[0], parts[1].replace("\\040", " "), parts[2], parts[3]
                mounts[mnt] = {"source": src, "fstype": fstype, "options": opts}
except OSError:
    pass

ws_mount = mounts.get("/workspace")
ws_global_mount = mounts.get("/workspace-global")

try:
    same_dev_as_root = os.stat("/workspace").st_dev == os.stat("/").st_dev
except OSError:
    same_dev_as_root = False

is_mounted = bool(ws_mount is not None or os.path.ismount("/workspace") or not same_dev_as_root)
result["mounted"] = is_mounted

if ws_mount:
    result["source"] = ws_mount.get("source")
    result["fstype"] = ws_mount.get("fstype")
    result["options"] = ws_mount.get("options")

try:
    st_vfs = os.statvfs("/workspace")
    total_bytes = st_vfs.f_frsize * st_vfs.f_blocks
    if total_bytes > 0:
        result["total_gb"] = round(total_bytes / (1024 ** 3), 2)
except OSError:
    total_bytes = 0

if not is_mounted and ws_global_mount is None:
    result["status"] = "no_volume"
    result["reason"] = "/workspace is not a mounted volume (resides on container root filesystem /)"
    print(json.dumps(result, ensure_ascii=False))
    raise SystemExit(2)

# Check if a RunPod Global Volume is being used
global_reasons = []

if ws_global_mount is not None or os.path.ismount("/workspace-global"):
    global_reasons.append("/workspace-global mountpoint present")

for env_key, env_val in os.environ.items():
    k_upper = env_key.upper()
    if "GLOBAL_VOLUME" in k_upper and str(env_val).strip().lower() not in {"", "0", "false", "no"}:
        global_reasons.append(f"env {env_key} is set")

src_l = (result["source"] or "").lower()
fs_l = (result["fstype"] or "").lower()
result["xfs"] = (fs_l == "xfs")
opts_l = (result["options"] or "").lower()
combined_sig = f"{src_l} {fs_l} {opts_l}"

is_moosefs = ("mfs" in src_l) or ("mfs" in fs_l) or ("mfsmaster" in opts_l)
global_tokens = (
    "global",
    "geesefs",
    "goofys",
    "s3fs",
    "mountpoint-s3",
    "rclone",
    "tigris",
    "juicefs",
    "objfs",
    "gcsfuse",
    "blobfuse",
)
if any(tok in combined_sig for tok in global_tokens):
    global_reasons.append(f"mount signature matches object/global storage ({result['source']}:{result['fstype']})")

# RunPod Global Volumes are FUSE-mounted object storage with two documented POSIX limitations:
# 1. "No permission bits: Global volumes cannot set file permission bits."
# 2. "Limited POSIX semantics: Global volumes do not support file locking, atomic rename, or hard links."
probe_dir = "/workspace-global" if (ws_global_mount is not None and os.path.isdir("/workspace-global")) else "/workspace"
probe_file = os.path.join(probe_dir, f".runpod_vol_probe_{os.getpid()}")
probe_link = f"{probe_file}.hl"
chmod_supported = True
hardlink_supported = True
try:
    with open(probe_file, "wb") as pf:
        pf.write(b"1")
    try:
        os.chmod(probe_file, 0o600)
        mode_600 = stat.S_IMODE(os.stat(probe_file).st_mode)
        os.chmod(probe_file, 0o755)
        mode_755 = stat.S_IMODE(os.stat(probe_file).st_mode)
        if mode_600 == mode_755:
            chmod_supported = False
    except OSError:
        chmod_supported = False

    try:
        os.link(probe_file, probe_link)
    except OSError:
        hardlink_supported = False
except OSError:
    pass
finally:
    for p in (probe_link, probe_file):
        try:
            if os.path.lexists(p):
                os.unlink(p)
        except OSError:
            pass

if not chmod_supported and not hardlink_supported:
    global_reasons.append("filesystem does not support POSIX permission bits (chmod) or hard links (Global Volume object storage)")
elif "fuse" in fs_l and not is_moosefs and (not chmod_supported or not hardlink_supported):
    global_reasons.append(f"FUSE mount ({result['fstype']}) lacks POSIX chmod/hardlink support")

if global_reasons:
    result["status"] = "global_volume"
    result["global_volume"] = True
    result["reason"] = "; ".join(global_reasons)

print(json.dumps(result, ensure_ascii=False))
raise SystemExit(0)
PY
}

# --- CPU confirm state (used by wait page and launch gate) ---
PIN_CORES=""
CPU_CONFIRM_REQUIRED=0
CPU_CONTINUE_FILE=/tmp/continue_cpu
CPU_WAIT_PORT="${CPU_WAIT_PORT:-${COMFY_WAIT_PORT:-8188}}"
CPU_PIN_CANDIDATE="$(compute_stable_pin_cores)"
rm -f "$CPU_CONTINUE_FILE"

APP_STATE_DIR="${APP_STATE_DIR:-/tmp/app_state}"
APP_ACTIVE_FILE="$APP_STATE_DIR/active_app"
APP_DESIRED_FILE="$APP_STATE_DIR/desired_app"
APP_PHASE_FILE="$APP_STATE_DIR/phase"
APP_DETAIL_FILE="$APP_STATE_DIR/detail"
mkdir -p "$APP_STATE_DIR"

read_state_value() {
  local path="$1"
  local default_value="${2:-}"
  if [[ -f "$path" ]]; then
    local value
    value="$(tr -d '\r' < "$path" 2>/dev/null || true)"
    if [[ -n "$value" ]]; then
      printf '%s\n' "$value"
      return 0
    fi
  fi
  printf '%s\n' "$default_value"
}

write_state_value() {
  local path="$1"
  local value="${2:-}"
  mkdir -p "$(dirname "$path")"
  printf '%s\n' "$value" > "$path"
}

normalize_app_name() {
  local app_name="${1:-}"
  case "$app_name" in
    comfyui|fizgig)
      printf '%s\n' "$app_name"
      ;;
    ai-toolkit)
      printf 'fizgig\n'
      ;;
    *)
      printf 'comfyui\n'
      ;;
  esac
}

set_app_runtime_state() {
  local active_app
  active_app="$(normalize_app_name "${1:-$(read_state_value "$APP_ACTIVE_FILE" comfyui)}")"
  local desired_app
  desired_app="$(normalize_app_name "${2:-$(read_state_value "$APP_DESIRED_FILE" "$active_app")}")"
  local phase="${3:-idle}"
  local detail="${4:-}"
  write_state_value "$APP_ACTIVE_FILE" "$active_app"
  write_state_value "$APP_DESIRED_FILE" "$desired_app"
  write_state_value "$APP_PHASE_FILE" "$phase"
  write_state_value "$APP_DETAIL_FILE" "$detail"
}

is_pid_alive() {
  local p="${1:-}"
  [[ -n "$p" ]] || return 1
  if ! kill -0 "$p" 2>/dev/null; then
    return 1
  fi
  if [[ -f "/proc/$p/status" ]]; then
    if grep -qE '^State:[[:space:]]*Z' "/proc/$p/status" 2>/dev/null; then
      return 1
    fi
  else
    local st
    st="$(ps -o stat= -p "$p" 2>/dev/null || echo "")"
    if [[ "$st" == *Z* ]]; then
      return 1
    fi
  fi
  return 0
}

placeholder_running() {
  is_pid_alive "${1:-}"
}

stop_placeholder_process() {
  local pid_var_name="$1"
  local -n placeholder_pid_ref="$pid_var_name"
  if placeholder_running "${placeholder_pid_ref:-}"; then
    kill "${placeholder_pid_ref}" 2>/dev/null || true
    sleep 0.5
    if placeholder_running "${placeholder_pid_ref:-}"; then
      kill -9 "${placeholder_pid_ref}" 2>/dev/null || true
    fi
  fi
  placeholder_pid_ref=""
}

# --- Temporary log page on port 8188 until ComfyUI starts ---
start_comfy_startup_placeholder() {
  local port="${COMFY_WAIT_PORT:-8188}"
  if placeholder_running "${COMFY_PLACEHOLDER_PID:-}"; then
    return 0
  fi
  /usr/bin/env python3 /scripts/comfy_wait_page.py \
    --port "$port" --refresh 2 \
    --files /server.log \
    --continue-file "$CPU_CONTINUE_FILE" \
    --cpu-pin-cores "$CPU_PIN_CANDIDATE" \
    >> /placeholder.log 2>&1 &
  export COMFY_PLACEHOLDER_PID=$!
  sleep 0.2
  if ! kill -0 "$COMFY_PLACEHOLDER_PID" 2>/dev/null; then
    echo "[placeholder][error] failed to start on :$port (see /placeholder.log)"
    return 1
  fi
  echo "[placeholder] started on :$port (pid=$COMFY_PLACEHOLDER_PID)"
}

start_comfy_switch_placeholder() {
  local port="${COMFY_WAIT_PORT:-8188}"
  if placeholder_running "${COMFY_PLACEHOLDER_PID:-}"; then
    return 0
  fi
  /usr/bin/env python3 /scripts/app_switch_page.py \
    --port "$port" \
    --state-dir "$APP_STATE_DIR" \
    --target-app comfyui \
    --source-app fizgig \
    >> /placeholder.log 2>&1 &
  export COMFY_PLACEHOLDER_PID=$!
  sleep 0.2
  if ! placeholder_running "${COMFY_PLACEHOLDER_PID:-}"; then
    echo "[placeholder][error] failed to start ComfyUI switch page on :$port"
    return 1
  fi
  echo "[placeholder] comfy switch page started on :$port (pid=$COMFY_PLACEHOLDER_PID)"
}

start_comfy_placeholder() {
  start_comfy_startup_placeholder "$@"
}

# Ensure nginx is up even if startup later halts on preflight.
NGINX_STARTED=0
NGINX_WARNED=0
nginx_http_ready() {
  local code=""
  if ! command -v curl >/dev/null 2>&1; then
    return 1
  fi
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 2 http://127.0.0.1:7860/ || true)"
  [[ "$code" =~ ^[0-9]{3}$ && "$code" != "000" ]]
}

nginx_config_test() {
  if command -v nginx >/dev/null 2>&1; then
    if ! nginx -t -c /etc/nginx/nginx.conf >/tmp/nginx_test.out 2>&1; then
      echo "[nginx][error] config test failed; see /tmp/nginx_test.out"
      cat /tmp/nginx_test.out
      return 1
    fi
  fi
  return 0
}

ensure_nginx_started() {
  if [[ "${NGINX_STARTED:-0}" == "1" ]]; then
    if nginx_http_ready; then
      return 0
    fi
    NGINX_STARTED=0
  fi

  if nginx_http_ready; then
    NGINX_STARTED=1
    return 0
  fi

  nginx_config_test || true

  local tries=0
  while (( tries < 3 )); do
    tries=$((tries + 1))
    if pgrep -x nginx >/dev/null 2>&1 && nginx_http_ready; then
      NGINX_STARTED=1
      return 0
    fi

    service nginx start >/dev/null 2>&1 || true
    if pgrep -x nginx >/dev/null 2>&1 && nginx_http_ready; then
      NGINX_STARTED=1
      echo "[nginx] started."
      return 0
    fi

    if [[ -x /etc/init.d/nginx ]]; then
      /etc/init.d/nginx start >/dev/null 2>&1 || true
      if pgrep -x nginx >/dev/null 2>&1 && nginx_http_ready; then
        NGINX_STARTED=1
        echo "[nginx] started."
        return 0
      fi
    fi

    if command -v nginx >/dev/null 2>&1; then
      nginx >/dev/null 2>&1 || true
      if pgrep -x nginx >/dev/null 2>&1 && nginx_http_ready; then
        NGINX_STARTED=1
        echo "[nginx] started."
        return 0
      fi
    fi

    sleep 0.5
  done

  if [[ "${NGINX_WARNED:-0}" == "0" ]]; then
    echo "[nginx][warn] failed to start."
    NGINX_WARNED=1
  fi
  return 1
}

keep_comfy_wait_stack_alive_forever() {
  echo "[fatal][wait] Keeping wait page stack alive on proxy (placeholder + nginx)."
  while true; do
    if [[ -z "${COMFY_PLACEHOLDER_PID:-}" ]] || ! kill -0 "${COMFY_PLACEHOLDER_PID}" 2>/dev/null; then
      start_comfy_placeholder || true
    fi
    ensure_nginx_started || true
    sleep 5
  done
}

write_comfy_env_init_script() {
  local target="/tmp/comfy_env_init.js"
  local tmp="${target}.tmp"
  if [[ "${STUDENT_MODE:-0}" == "1" ]] || [[ -z "${API_KEY_COMFY_ORG:-}" ]] || [[ "${API_KEY_COMFY_ORG}" == *"RUNPOD_SECRET_"* ]]; then
    printf '/* comfy_env_init: disabled */\n' > "$tmp"
  else
    python3 - <<'PY' > "$tmp"
import json, os
key = os.environ.get("API_KEY_COMFY_ORG", "").strip()
if key:
    print("(function(){try{if(!localStorage.getItem('comfy_api_key')){localStorage.setItem('comfy_api_key'," + json.dumps(key) + ");}}catch(_){}})();")
else:
    print("/* comfy_env_init: disabled */")
PY
  fi
  chmod 0644 "$tmp"
  mv -f "$tmp" "$target"
}

# Start placeholder before any preflight checks so failures are visible in UI.
write_comfy_env_init_script || true
start_comfy_placeholder || true
ensure_nginx_started || true

# --- CUDA forward compatibility helper (mirrors runpod/comfyui 2.5.0+ logic) ---
CUDA_COMPAT_DIR="${CUDA_COMPAT_DIR:-/opt/cuda-compat}"
CUDA_COMPAT_STATUS="not installed"

probe_libcuda() {
  python3 - <<'PY' 2>/dev/null || echo "0 -1 none"
import ctypes
try:
    lib = ctypes.CDLL("libcuda.so.1")
except OSError:
    print("0 -1 none")
    raise SystemExit
version = ctypes.c_int(0)
lib.cuDriverGetVersion(ctypes.byref(version))
rc = lib.cuInit(0)
path = "unknown"
with open("/proc/self/maps", "r", encoding="utf-8", errors="ignore") as maps:
    for line in maps:
        if "libcuda.so" in line:
            path = line.split()[-1]
            break
print(version.value, rc, path)
PY
}

drop_runtime_cuda_compat() {
  local conf
  for conf in /etc/ld.so.conf.d/*.conf; do
    [[ -f "$conf" ]] || continue
    if grep -qE '^[[:space:]]*/usr/local/cuda[^/]*/compat/?[[:space:]]*$' "$conf"; then
      mv "$conf" "$conf.disabled-by-start-sh" 2>/dev/null || true
    fi
  done
  ldconfig 2>/dev/null || true
}

image_cuda_version() {
  python3 - <<'PY' 2>/dev/null || echo 0
import json
import re
import subprocess
try:
    with open("/usr/local/cuda/version.json", "r", encoding="utf-8") as f:
        major, minor = json.load(f)["cuda"]["version"].split(".")[:2]
except Exception:
    out = subprocess.run(["/usr/local/cuda/bin/nvcc", "--version"], capture_output=True, text=True).stdout
    m = re.search(r"release (\d+)\.(\d+)", out or "")
    if not m:
        print(0)
        raise SystemExit
    major, minor = m.groups()
print(int(major) * 1000 + int(minor) * 10)
PY
}

find_host_libcuda_dir() {
  local lib
  while IFS= read -r lib; do
    [[ -z "$lib" || "$lib" == */compat/* ]] && continue
    if [[ -e "$lib" ]]; then
      dirname "$lib"
      return 0
    fi
  done < <(
    { ldconfig -p 2>/dev/null | awk '$1 == "libcuda.so.1" {print $NF}'; printf '%s\n' /usr/lib/x86_64-linux-gnu/libcuda.so.1 /usr/lib64/libcuda.so.1; }
  )
}

setup_cuda_compat() {
  if [[ ! -e "$CUDA_COMPAT_DIR/libcuda.so.1" ]]; then
    return 0
  fi

  local host_ver=0 host_rc=-1 host_path=none
  local compat_ver=0 compat_rc=-1 compat_path=none
  local runtime_note="" host_dir="" override_ver=0 override_rc=-1 override_path=none image_ver=0 opted_out=0

  IFS=' ' read -r host_ver host_rc host_path <<< "$(probe_libcuda)"

  if [[ "${DISABLE_CUDA_COMPAT:-0}" == "1" ]]; then
    opted_out=1
    if [[ "$host_path" == */compat/* && "${host_rc:--1}" != "0" ]]; then
      CUDA_COMPAT_STATUS="UNAVAILABLE (DISABLE_CUDA_COMPAT=1 left compat enabled by container runtime: $host_path, cuInit=$host_rc)"
    elif [[ "$host_path" == */compat/* ]]; then
      CUDA_COMPAT_STATUS="disabled (DISABLE_CUDA_COMPAT=1); runtime compat kept (CUDA $host_ver via $host_path)"
    else
      CUDA_COMPAT_STATUS="disabled (DISABLE_CUDA_COMPAT=1)"
    fi
  else
    if [[ "$host_path" == */compat/* ]]; then
      drop_runtime_cuda_compat
      runtime_note="; removed runtime-enabled compat (cuInit=$host_rc)"
      IFS=' ' read -r host_ver host_rc host_path <<< "$(probe_libcuda)"
    fi

    if [[ "$host_path" == */compat/* ]]; then
      host_dir="$(find_host_libcuda_dir || true)"
      if [[ -n "$host_dir" ]]; then
        IFS=' ' read -r override_ver override_rc override_path <<< "$(LD_LIBRARY_PATH="$host_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" probe_libcuda)"
        if [[ "${override_path:-none}" != "none" && "$override_path" != */compat/* ]]; then
          export LD_LIBRARY_PATH="$host_dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
          runtime_note="; overrode runtime compat via LD_LIBRARY_PATH=$host_dir"
          host_ver="$override_ver"
          host_rc="$override_rc"
          host_path="$override_path"
        fi
      fi
    fi

    IFS=' ' read -r compat_ver compat_rc compat_path <<< "$(LD_LIBRARY_PATH="$CUDA_COMPAT_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" probe_libcuda)"
  fi

  if [[ "$opted_out" == "1" ]]; then
    :
  elif [[ "${host_path:-none}" == "none" ]]; then
    CUDA_COMPAT_STATUS="skipped (no host NVIDIA driver visible)$runtime_note"
  elif [[ "$host_path" == */compat/* ]]; then
    if [[ "${host_rc:--1}" == "0" ]]; then
      CUDA_COMPAT_STATUS="ENABLED by container runtime (CUDA $host_ver via $host_path)"
    else
      CUDA_COMPAT_STATUS="UNAVAILABLE (runtime compat $host_path failed cuInit=$host_rc)"
    fi
  elif (( ${compat_ver:-0} <= 0 )); then
    image_ver="$(image_cuda_version)"
    if (( ${image_ver:-0} > 0 && ${host_ver:-0} >= image_ver )); then
      CUDA_COMPAT_STATUS="not needed (host driver supports CUDA $host_ver)$runtime_note"
    else
      CUDA_COMPAT_STATUS="UNAVAILABLE (compat did not load; host CUDA $host_ver, image CUDA ${image_ver:-unknown})$runtime_note"
    fi
  elif (( ${host_ver:-0} >= ${compat_ver:-0} )); then
    CUDA_COMPAT_STATUS="not needed (host driver supports CUDA $host_ver)$runtime_note"
  elif [[ "${compat_rc:--1}" == "0" && "$compat_path" != "$host_path" ]]; then
    export LD_LIBRARY_PATH="$CUDA_COMPAT_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    CUDA_COMPAT_STATUS="ENABLED (host driver CUDA $host_ver -> CUDA $compat_ver via $compat_path)"
  else
    local reason="cuInit returned $compat_rc"
    case "$compat_rc" in
      804) reason="this GPU does not support CUDA forward compatibility (GeForce cards are not supported)" ;;
      803) reason="host driver branch is not supported by bundled compat driver" ;;
    esac
    if (( ${host_ver:-0} >= 13000 )); then
      CUDA_COMPAT_STATUS="not enabled ($reason); using native CUDA $host_ver minor-version compatibility$runtime_note"
    else
      CUDA_COMPAT_STATUS="UNAVAILABLE (host driver CUDA $host_ver < image CUDA $compat_ver; $reason)$runtime_note"
    fi
  fi

  echo "[cuda] CUDA forward compat: $CUDA_COMPAT_STATUS"
}

setup_cuda_compat || true

# --- CUDA preflight (bail early) ---
echo "STAGE: Checking CUDA initialization"
CUDA_PREFLIGHT_ATTEMPTS="${CUDA_PREFLIGHT_ATTEMPTS:-6}"
CUDA_PREFLIGHT_DELAY="${CUDA_PREFLIGHT_DELAY:-2}"
CUDA_OK=0
CUDA_DIAG='{"ok":false,"error":"preflight did not run"}'
for ((cuda_try=1; cuda_try<=CUDA_PREFLIGHT_ATTEMPTS; cuda_try++)); do
  if CUDA_DIAG="$(cuda_probe_json 2>&1)"; then
    CUDA_OK=1
    echo "[cuda] preflight passed: ${CUDA_DIAG}"
    break
  fi
  echo "[cuda][warn] preflight attempt ${cuda_try}/${CUDA_PREFLIGHT_ATTEMPTS} failed: ${CUDA_DIAG}"
  if (( cuda_try < CUDA_PREFLIGHT_ATTEMPTS )); then
    sleep "$CUDA_PREFLIGHT_DELAY"
  fi
done

if [[ "$CUDA_OK" != "1" ]]; then
  cat << 'EOF'
  ███████╗██╗  ██╗██╗████████╗    ██████╗  ██████╗ ██████╗
  ██╔════╝██║  ██║██║╚══██╔══╝    ██╔══██╗██╔═══██╗██╔══██╗
  ███████╗███████║██║   ██║       ██████╔╝██║   ██║██║  ██║
  ╚════██║██╔══██║██║   ██║       ██╔═══╝ ██║   ██║██║  ██║
  ███████║██║  ██║██║   ██║       ██║     ╚██████╔╝██████╔╝
  ╚══════╝╚═╝  ╚═╝╚═╝   ╚═╝       ╚═╝      ╚═════╝ ╚═════╝

      this pod failed CUDA runtime initialization
          deploy a new pod on a different host

EOF
  echo "CUDA initialization failed: ${CUDA_DIAG}" >> ~/comfyui_error.log
  echo "STAGE: Host driver failure"
  echo "[fatal][gpu] CUDA runtime initialization failed on this host."
  echo "[fatal][gpu_diag] ${CUDA_DIAG}"
  echo "[fatal][action] Startup halted. Redeploy this pod on a healthy host."
  start_comfy_placeholder || true
  ensure_nginx_started || true
  keep_comfy_wait_stack_alive_forever
fi

# --- Host GPU overload preflight (non-blocking warning; pod deploys normally) ---
echo "STAGE: Checking GPU load"
GPU_OVERLOAD_DIAG="$(gpu_overload_probe_json 2>&1 || true)"
echo "[gpu] load probe result: ${GPU_OVERLOAD_DIAG}"

if [[ "$GPU_OVERLOAD_DIAG" == *'"status": "gpu_overload"'* ]] || [[ "$GPU_OVERLOAD_DIAG" == *'"overloaded": true'* ]]; then
  GPU_UTIL_SUMMARY="100"
  GPU_POWER_SUMMARY="unknown power"
  GPU_VRAM_SUMMARY="0 MiB"
  GPU_NAME_SUMMARY="GPU"
  if parsed_gpu_summary="$(GPU_OVERLOAD_JSON="$GPU_OVERLOAD_DIAG" python3 - <<'PY' 2>/dev/null
import json, os
try:
    d = json.loads(os.environ.get("GPU_OVERLOAD_JSON", "{}"))
except Exception:
    raise SystemExit(1)
util = d.get("gpu_util_avg")
util_str = str(util) if util is not None else "?"
p_draw = d.get("power_draw_w")
p_lim = d.get("power_limit_w")
if p_draw is not None and p_lim is not None:
    power_str = f"{int(round(p_draw))}W/{int(round(p_lim))}W"
elif p_draw is not None:
    power_str = f"{int(round(p_draw))}W"
else:
    power_str = "n/a"
ext_vram = d.get("external_vram_mib")
vram_str = f"{ext_vram} MiB" if ext_vram is not None else "n/a"
name_str = str(d.get("gpu_name") or "GPU").replace("\t", " ").replace("\n", " ")
print(f"{util_str}\t{power_str}\t{vram_str}\t{name_str}")
PY
  )"; then
    IFS=$'\t' read -r GPU_UTIL_SUMMARY GPU_POWER_SUMMARY GPU_VRAM_SUMMARY GPU_NAME_SUMMARY <<< "$parsed_gpu_summary"
  fi

  cat << 'EOF'
   ██████╗ ██████╗ ██╗   ██╗     ██████╗ ██╗   ██╗███████╗██████╗ ██╗      ██████╗  █████╗ ██████╗
  ██╔════╝ ██╔══██╗██║   ██║    ██╔═══██╗██║   ██║██╔════╝██╔══██╗██║     ██╔═══██╗██╔══██╗██╔══██╗
  ██║  ███╗██████╔╝██║   ██║    ██║   ██║██║   ██║█████╗  ██████╔╝██║     ██║   ██║███████║██║  ██║
  ██║   ██║██╔═══╝ ██║   ██║    ██║   ██║╚██╗ ██╔╝██╔══╝  ██╔══██╗██║     ██║   ██║██╔══██║██║  ██║
  ╚██████╔╝██║     ╚██████╔╝    ╚██████╔╝ ╚████╔╝ ███████╗██║  ██║███████╗╚██████╔╝██║  ██║██████╔╝
   ╚═════╝ ╚═╝      ╚═════╝      ╚═════╝   ╚═══╝  ╚══════╝╚═╝  ╚═╝╚══════╝ ╚═════╝ ╚═╝  ╚═╝╚═════╝
EOF
  cat << EOF
  ================================================================================
  WARNING: HOST GPU IS OVERLOADED FROM STARTUP (EXTERNAL HOST PROCESS)
  --------------------------------------------------------------------------------
  GPU: ${GPU_NAME_SUMMARY} | Load: ${GPU_UTIL_SUMMARY}% | Power: ${GPU_POWER_SUMMARY} | External VRAM: ${GPU_VRAM_SUMMARY}
  This GPU is already heavily loaded by a process on the host BEFORE ComfyUI
  started. This cannot be fixed from inside the container.
  Deployment will continue normally to completion, but inference performance on
  this pod will be severely degraded. Redeploy this pod on a different host.

  ВНИМАНИЕ: GPU НА ЭТОМ ПОДЕ ПЕРЕГРУЖЕН С САМОГО НАЧАЛА ЗАГРУЗКИ
  Видеокарту нагружает сторонний процесс на хосте ещё до запуска ComfyUI.
  Обойти это изнутри контейнера нельзя. Сам под штатно додеплоится до конца,
  но скорость генерации будет сильно снижена. Рекомендуем пересоздать под на
  другом хосте.
  ================================================================================
EOF
  echo "[warn][gpu_overload] Host GPU is already overloaded (${GPU_UTIL_SUMMARY}% GPU utilization, ${GPU_POWER_SUMMARY}, ${GPU_VRAM_SUMMARY} external VRAM) before ComfyUI even started — a runaway or background process on the host is consuming this GPU."
  echo "[warn][gpu_overload_action] Deployment will continue normally to completion, but ComfyUI performance on this pod will be severely degraded. Redeploy this pod on a different host."
  echo "[warn][gpu_overload_ru] GPU на этом поде уже перегружен (${GPU_UTIL_SUMMARY}% загрузки GPU, ${GPU_POWER_SUMMARY}, ${GPU_VRAM_SUMMARY} занято вне контейнера) с самого начала до запуска ComfyUI — видеокарту нагружает сторонний процесс на самом хосте. Сам под штатно додеплоится до конца, но генерация будет сильно тормозить. Рекомендуем пересоздать под на другом хосте."
  echo "[warn][gpu_overload_agent] AGENT DEPLOYMENT WARNING: Host GPU is overloaded from the very beginning of pod startup (${GPU_UTIL_SUMMARY}% utilization). Do NOT stop deployment — let the pod deploy to completion, but warn the user prominently that the host GPU is overloaded by a host-level bug/process and recommend moving to another host."
  echo "[warn][gpu_overload_diag] ${GPU_OVERLOAD_DIAG}"
fi

# --- Host GPU performance & throttle preflight (non-blocking warning; pod deploys normally) ---
echo "STAGE: Checking GPU performance"
GPU_PERF_DIAG="$(gpu_perf_probe_json 2>&1 || true)"
echo "[gpu] perf probe result: ${GPU_PERF_DIAG}"

if parsed_perf_summary="$(GPU_PERF_JSON="$GPU_PERF_DIAG" python3 - <<'PY' 2>/dev/null
import json, os
try:
    d = json.loads(os.environ.get("GPU_PERF_JSON", "{}"))
except Exception:
    raise SystemExit(1)

gpu_name = str(d.get("gpu_name") or "GPU").replace("\t", " ").replace("\n", " ")
measured = d.get("measured_tflops")
expected = d.get("expected_tflops")
pct = d.get("compute_pct")
dtype = d.get("dtype") or "bf16"

if pct is not None and measured is not None and expected is not None:
    perf_str = f"{pct}% of normal ({measured} / ~{expected} TFLOPS {dtype})"
elif measured is not None:
    perf_str = f"{measured} TFLOPS {dtype} (baseline unknown)"
else:
    perf_str = f"n/a ({d.get('reason') or d.get('status') or 'unavailable'})"

sm = d.get("sm_clock_mhz")
sm_max = d.get("max_sm_clock_mhz")
sm_pct = d.get("sm_clock_pct")
if sm is not None and sm_max is not None and sm_pct is not None:
    sm_str = f"{sm}/{sm_max} MHz ({sm_pct}%)"
elif sm is not None:
    sm_str = f"{sm} MHz"
else:
    sm_str = "n/a"

p_draw = d.get("power_draw_w")
p_lim = d.get("power_limit_w")
if p_draw is not None and p_lim is not None:
    pwr_str = f"{int(round(p_draw))}W/{int(round(p_lim))}W"
elif p_draw is not None:
    pwr_str = f"{int(round(p_draw))}W"
else:
    pwr_str = "n/a"

temp_str = f"{d['temp_c']}C" if d.get("temp_c") is not None else "n/a"
pstate_str = str(d.get("pstate") or "n/a")
bad_flags = []
for flag in (d.get("load_throttle_reasons") or []) + (d.get("idle_throttle_reasons") or []):
    if flag != "GpuIdle" and flag not in bad_flags:
        bad_flags.append(flag)
throttle_str = ", ".join(bad_flags) if bad_flags else "none"
pct_str = str(pct) if pct is not None else "?"
reason_str = str(d.get("reason") or "throttled").replace("\t", " ").replace("\n", " ")

print(f"{gpu_name}\t{perf_str}\t{sm_str}\t{pwr_str}\t{temp_str}\t{pstate_str}\t{throttle_str}\t{pct_str}\t{reason_str}")
PY
)"; then
  IFS=$'\t' read -r GPU_PERF_NAME GPU_PERF_SUMMARY GPU_PERF_SM GPU_PERF_PWR GPU_PERF_TEMP GPU_PERF_PSTATE GPU_PERF_THROTTLE GPU_PERF_PCT GPU_PERF_REASON <<< "$parsed_perf_summary"
  echo "[gpu] compute health: ${GPU_PERF_NAME} — ${GPU_PERF_SUMMARY} | SM: ${GPU_PERF_SM} | Power: ${GPU_PERF_PWR} | Temp: ${GPU_PERF_TEMP} | P-state: ${GPU_PERF_PSTATE} | Throttle: ${GPU_PERF_THROTTLE}"
else
  GPU_PERF_NAME="GPU"
  GPU_PERF_SUMMARY="n/a"
  GPU_PERF_SM="n/a"
  GPU_PERF_PWR="n/a"
  GPU_PERF_TEMP="n/a"
  GPU_PERF_PSTATE="n/a"
  GPU_PERF_THROTTLE="unknown"
  GPU_PERF_PCT="?"
  GPU_PERF_REASON="GPU compute throttling detected"
fi

if [[ "$GPU_PERF_DIAG" == *'"status": "gpu_throttled"'* ]] || [[ "$GPU_PERF_DIAG" == *'"throttled": true'* ]]; then
  cat << 'EOF'
   ██████╗ ██████╗ ██╗   ██╗    ████████╗██╗  ██╗██████╗  ██████╗ ████████╗████████╗██╗     ███████╗██████╗
  ██╔════╝ ██╔══██╗██║   ██║    ╚══██╔══╝██║  ██║██╔══██╗██╔═══██╗╚══██╔══╝╚══██╔══╝██║     ██╔════╝██╔══██╗
  ██║  ███╗██████╔╝██║   ██║       ██║   ███████║██████╔╝██║   ██║   ██║      ██║   ██║     █████╗  ██║  ██║
  ██║   ██║██╔═══╝ ██║   ██║       ██║   ██╔══██║██╔══██╗██║   ██║   ██║      ██║   ██║     ██╔══╝  ██║  ██║
  ╚██████╔╝██║     ╚██████╔╝       ██║   ██║  ██║██║  ██║╚██████╔╝   ██║      ██║   ███████╗███████╗██████╔╝
   ╚═════╝ ╚═╝      ╚═════╝        ╚═╝   ╚═╝  ╚═╝╚═╝  ╚═╝ ╚═════╝    ╚═╝      ╚═╝   ╚══════╝╚══════╝╚═════╝
EOF
  cat << EOF
  ================================================================================
  WARNING: GPU HARDWARE / POWER THROTTLING DETECTED (${GPU_PERF_PCT}% OF NORMAL COMPUTE)
  --------------------------------------------------------------------------------
  GPU: ${GPU_PERF_NAME} | Compute: ${GPU_PERF_SUMMARY}
  SM Clock: ${GPU_PERF_SM} | Power: ${GPU_PERF_PWR} | Temp: ${GPU_PERF_TEMP} | P-state: ${GPU_PERF_PSTATE} | Flags: ${GPU_PERF_THROTTLE}
  Reason: ${GPU_PERF_REASON}
  This GPU is severely clock- or power-clamped on the host hardware (for example
  stuck SW Power Cap / bad power delivery / thermal throttle). It cannot be fixed
  from inside the container. Pod deployment continues normally, but inference will
  be much slower than normal. Terminate and redeploy on a different host.

  ВНИМАНИЕ: ОБНАРУЖЕН ТРОТТЛИНГ GPU НА ХОСТЕ (${GPU_PERF_PCT}% ОТ НОРМЫ)
  Видеокарта аппаратно или программно зажата по частотам/питанию на стороне хоста
  (например, зависший SW Power Cap или проблема с питанием/охлаждением). Исправить
  это изнутри контейнера нельзя. Деплой продолжится штатно, но генерация будет
  значительно медленнее нормы — пересоздайте под на другом хосте.
  ================================================================================
EOF
  echo "[warn][gpu_throttle] GPU compute performance throttled: ${GPU_PERF_NAME} running at ${GPU_PERF_SUMMARY} (SM: ${GPU_PERF_SM}, Power: ${GPU_PERF_PWR}, Temp: ${GPU_PERF_TEMP}, P-state: ${GPU_PERF_PSTATE}, Throttle: ${GPU_PERF_THROTTLE}). Reason: ${GPU_PERF_REASON}"
  echo "[warn][gpu_throttle_action] Deployment will continue normally, but inference speed on this GPU is degraded (${GPU_PERF_PCT}% of normal). Redeploy on a different host and report this pod ID to RunPod."
  echo "[warn][gpu_throttle_ru] GPU на этом поде задушен хостом и работает на ${GPU_PERF_PCT}% от нормы (${GPU_PERF_SUMMARY}, SM: ${GPU_PERF_SM}, Power: ${GPU_PERF_PWR}, Throttle: ${GPU_PERF_THROTTLE}). Исправить изнутри контейнера нельзя — рекомендуем пересоздать под на другом хосте."
  echo "[warn][gpu_throttle_diag] ${GPU_PERF_DIAG}"
fi

# --- Workspace volume preflight (halt if no volume mounted; warn if Global Volume) ---
echo "STAGE: Checking workspace volume"
VOLUME_DIAG=""
VOLUME_RC=0
VOLUME_DIAG="$(volume_probe_json 2>&1)" || VOLUME_RC=$?
echo "[volume] probe result (rc=${VOLUME_RC}): ${VOLUME_DIAG}"

if [[ "$VOLUME_RC" == "2" ]] || [[ "$VOLUME_DIAG" == *'"status": "no_volume"'* ]]; then
  cat << 'EOF'
  ███╗   ██╗ ██████╗     ██╗   ██╗ ██████╗ ██╗     ██╗   ██╗███╗   ███╗███████╗
  ████╗  ██║██╔═══██╗    ██║   ██║██╔═══██╗██║     ██║   ██║████╗ ████║██╔════╝
  ██╔██╗ ██║██║   ██║    ██║   ██║██║   ██║██║     ██║   ██║██╔████╔██║█████╗  
  ██║╚██╗██║██║   ██║    ╚██╗ ██╔╝██║   ██║██║     ██║   ██║██║╚██╔╝██║██╔══╝  
  ██║ ╚████║╚██████╔╝     ╚████╔╝ ╚██████╔╝███████╗╚██████╔╝██║ ╚═╝ ██║███████╗
  ╚═╝  ╚═══╝ ╚═════╝       ╚═══╝   ╚═════╝ ╚══════╝ ╚═════╝ ╚═╝     ╚═╝╚══════╝

        no Volume Disk is mounted at /workspace — deployment halted
     edit this pod in RunPod to add a 200 GB Volume Disk at /workspace

EOF
  echo "No volume disk mounted at /workspace: ${VOLUME_DIAG}" >> ~/comfyui_error.log
  echo "STAGE: No volume disk mounted"
  echo "[fatal][volume] No Volume Disk is mounted at /workspace. Due to recent RunPod changes, pods can spawn without a Volume Disk attached automatically, so deployment has been stopped."
  echo "[fatal][volume_action] How to edit your Pod to add a Volume Disk: 1) Open RunPod Console (https://console.runpod.io/pods). 2) Click the three dots (...) next to this Pod and select 'Edit Pod'. 3) Set 'Volume Disk' to 200 GB (Mount Path: /workspace). 4) Click 'Save' to restart the Pod with the volume attached."
  echo "[fatal][volume_ru] В /workspace не примонтирован диск тома (Volume Disk). Из-за новых функций RunPod диск тома может не создаваться автоматически вместе с подом, поэтому развёртывание остановлено. Как отредактировать под и добавить Volume Disk: 1) Откройте RunPod Console (https://console.runpod.io/pods). 2) Нажмите на три точки (...) рядом с этим подом и выберите «Edit Pod». 3) Укажите размер «Volume Disk» 200 GB (путь монтирования: /workspace). 4) Нажмите «Save», чтобы перезапустить под с диском."
  echo "[fatal][agent_action] AGENT DEPLOYMENT INSTRUCTION: No Volume Disk is mounted at /workspace and deployment is stopped. Propose to the user to add 200 GB of Volume Disk space to this pod at /workspace (edit/update the pod with Volume Disk = 200 GB mounted at /workspace, or redeploy with 200 GB volume disk)."
  echo "[fatal][volume_diag] ${VOLUME_DIAG}"
  start_comfy_placeholder || true
  ensure_nginx_started || true
  keep_comfy_wait_stack_alive_forever
elif [[ "$VOLUME_DIAG" == *'"status": "global_volume"'* ]]; then
  cat << 'EOF'
  ================================================================================
  WARNING: RUNPOD GLOBAL VOLUME IN USE ($0.10/GB/MONTH ONGOING CHARGE)
  --------------------------------------------------------------------------------
  A Global Volume is mounted in place of a local Pod Volume Disk.
  Deployment will continue normally, but remember:
  Global Volumes are NOT automatically deleted when you terminate this Pod!
  If you do not manually delete the Global Volume after use, RunPod will continue
  charging you $0.10/GB/month (10c/GB).
  ================================================================================
EOF
  echo "[warn][global_volume] A RunPod Global Volume is being used in place of a Pod Volume Disk."
  echo "[warn][global_volume_action] If you do not manually delete the Global Volume after terminating this Pod, RunPod will continue charging you \$0.10/GB/month (10c/GB). Deployment is continuing normally."
  echo "[warn][global_volume_ru] Вместо обычного Volume Disk используется Global Volume. Развёртывание продолжается в штатном режиме, но помните: Global Volume НЕ удаляется автоматически вместе с подом! Если вы не удалите Global Volume вручную после завершения работы, RunPod будет продолжать списывать 10 центов за ГБ в месяц (\$0.10/GB)."
  echo "[warn][global_volume_agent] AGENT DEPLOYMENT WARNING: A RunPod Global Volume is utilized in place of a Pod Volume Disk. Do NOT stop deployment, but warn the user during deploy that Global Volumes are not deleted when the pod is terminated and RunPod will charge \$0.10/GB/month (10c/GB) if they do not delete the Global Volume afterward."
  echo "[warn][global_volume_diag] ${VOLUME_DIAG}"
fi

WORKSPACE_XFS=0
if [[ "$VOLUME_DIAG" == *'"xfs": true'* ]] || [[ "$VOLUME_DIAG" == *'"fstype": "xfs"'* ]] || [[ "$(findmnt -n -o FSTYPE /workspace 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)" == "xfs" ]]; then
  WORKSPACE_XFS=1
  echo "[volume] /workspace drive is xfs (fast local NVMe volume disk detected); --fast-disk will be enabled for ComfyUI."
fi
export WORKSPACE_XFS

# --- CPU preflight (warn + confirm on overload) ---
if check_cpu_overload; then
  CPU_CONFIRM_REQUIRED=1
  echo "STAGE: Host CPU overload confirmation"
  cat <<'EOF'
███████╗ ██████╗  ██████╗ ██████╗     ███╗   ██╗███╗   ███╗
██╔════╝██╔═══██╗██╔════╝██╔═══██╗    ████╗  ██║████╗ ████║
█████╗  ██║   ██║██║     ██║   ██║    ██╔██╗ ██║██╔████╔██║
██╔══╝  ██║   ██║██║     ██║   ██║    ██║╚██╗██║██║╚██╔╝██║
██║     ╚██████╔╝╚██████╗╚██████╔╝    ██║ ╚████║██║ ╚═╝ ██║
╚═╝      ╚═════╝  ╚═════╝ ╚═════╝     ╚═╝  ╚═══╝╚═╝     ╚═╝

[fatal][cpu] Host CPU resources are in a degraded state (CPU overload), making this host run ~3× slower than expected. Move this pod to a different host.
[fatal][cpu_action] If you keep landing on the same host, change your placement: switch to Secure, or (if you're on Community) choose a different GPU model and/or tweak your filters so you hit a different pool of machines. You can message RunPod support, but in practice they're usually not helpful for Community host problem.
[cpu][action] Confirm on the waiting page to continue startup anyway.
EOF
  echo "[cpu] Startup will continue, but ComfyUI launch is gated on web confirmation."
fi

mkdir -p /workspace

# --- Fizgig LoRA & Fine-tune Studio ---
FIZGIG_DIR="${FIZGIG_DIR:-/workspace/Fizgig}"
FIZGIG_REPO_URL="${FIZGIG_REPO_URL:-https://github.com/shootthesound/Fizgig.git}"
FIZGIG_REPO_REF="${FIZGIG_REPO_REF:-master}"
FIZGIG_VENV="${FIZGIG_VENV:-$FIZGIG_DIR/venv}"
FIZGIG_UI_PORT="${FIZGIG_UI_PORT:-8081}"
FIZGIG_UPDATE="${FIZGIG_UPDATE:-1}"
FIZGIG_APP_PID=""
export FIZGIG_HOME="$FIZGIG_DIR"
export INSIGHTFACE_HOME="/workspace/.cache/insightface"

run_model_sync() {
  local sync_script="/scripts/sync_comfy_fizgig_models.py"
  if [[ ! -f "$sync_script" && -f "/workspace/scripts/sync_comfy_fizgig_models.py" ]]; then
    sync_script="/workspace/scripts/sync_comfy_fizgig_models.py"
  fi
  if [[ -f "$sync_script" ]]; then
    python3 "$sync_script" /workspace 2>&1 | tee -a /fizgig_setup.log || true
  fi
}
export -f run_model_sync

# Temporary log page on Fizgig port until UI starts
start_fizgig_startup_placeholder() {
  if placeholder_running "${FIZGIG_PLACEHOLDER_PID:-}"; then
    return 0
  fi
  /usr/bin/env python3 /scripts/fizgig_wait_page.py \
    --port "$FIZGIG_UI_PORT" \
    --files /fizgig_setup.log \
    >> /fizgig_placeholder.log 2>&1 &
  export FIZGIG_PLACEHOLDER_PID=$!
  sleep 0.2
  if ! placeholder_running "${FIZGIG_PLACEHOLDER_PID:-}"; then
    echo "[fizgig placeholder][error] failed to start on :$FIZGIG_UI_PORT" >> /fizgig_setup.log
    return 1
  fi
  echo "[fizgig placeholder] started on :$FIZGIG_UI_PORT (pid=$FIZGIG_PLACEHOLDER_PID)" >> /fizgig_setup.log
}

start_fizgig_switch_placeholder() {
  if placeholder_running "${FIZGIG_PLACEHOLDER_PID:-}"; then
    return 0
  fi
  /usr/bin/env python3 /scripts/app_switch_page.py \
    --port "$FIZGIG_UI_PORT" \
    --state-dir "$APP_STATE_DIR" \
    --target-app fizgig \
    --source-app comfyui \
    >> /fizgig_placeholder.log 2>&1 &
  export FIZGIG_PLACEHOLDER_PID=$!
  sleep 0.2
  if ! placeholder_running "${FIZGIG_PLACEHOLDER_PID:-}"; then
    echo "[fizgig placeholder][error] failed to start switch page on :$FIZGIG_UI_PORT" >> /fizgig_setup.log
    return 1
  fi
  echo "[fizgig placeholder] switch page started on :$FIZGIG_UI_PORT (pid=$FIZGIG_PLACEHOLDER_PID)" >> /fizgig_setup.log
}

start_fizgig_placeholder() {
  start_fizgig_startup_placeholder "$@"
}

is_fizgig_venv_healthy() {
  [[ -f "$FIZGIG_DIR/fizgig.py" && -f "$FIZGIG_VENV/bin/python" ]] || return 1
  "$FIZGIG_VENV/bin/python" -c "import torch, torchvision, diffusers, transformers" >/dev/null 2>&1
}

prepare_fizgig_runtime() {
  set +e
  if [[ -f "/tmp/fizgig_prep.done" ]]; then
    if is_fizgig_venv_healthy; then
      run_model_sync
      echo "[fizgig] runtime already prepared in this session; skipping redundant prep" >> /fizgig_setup.log
      return 0
    else
      echo "[fizgig][warn] previous prep marker found but venv health check failed; re-running preparation" >> /fizgig_setup.log
      rm -f "/tmp/fizgig_prep.done" "$FIZGIG_DIR/.prepared" "$FIZGIG_VENV/.isolated_torch_linked" 2>/dev/null || true
    fi
  fi

  local lock_file="/tmp/fizgig_prep.lock"
  if [[ -f "$lock_file" ]]; then
    local lock_pid
    lock_pid="$(cat "$lock_file" 2>/dev/null || echo)"
    if [[ -n "$lock_pid" && "$lock_pid" != "$$" ]] && is_pid_alive "$lock_pid"; then
      echo "[fizgig] background preparation is currently running (pid=$lock_pid); waiting for it..." >> /fizgig_setup.log
      while is_pid_alive "$lock_pid" && [[ ! -f "/tmp/fizgig_prep.done" ]]; do
        sleep 1
      done
      echo "[fizgig] background preparation finished." >> /fizgig_setup.log
    fi
    rm -f "$lock_file" 2>/dev/null || true
  fi

  if [[ -f "/tmp/fizgig_prep.done" ]]; then
    if is_fizgig_venv_healthy; then
      run_model_sync
      return 0
    else
      rm -f "/tmp/fizgig_prep.done" "$FIZGIG_DIR/.prepared" "$FIZGIG_VENV/.isolated_torch_linked" 2>/dev/null || true
    fi
  fi

  echo "$$" > "$lock_file"
  echo "[fizgig] setting up in $FIZGIG_DIR" >> /fizgig_setup.log
  mkdir -p "$FIZGIG_DIR" "$FIZGIG_DIR/user_data/models" "$FIZGIG_DIR/user_data/profiles" "$FIZGIG_DIR/user_data/cache" "$FIZGIG_DIR/datasets"

  # 1. Clone or update repository from git
  local old_commit="none"
  if [[ -d "$FIZGIG_DIR/.git" ]]; then
    old_commit="$(git -C "$FIZGIG_DIR" rev-parse HEAD 2>/dev/null || echo "none")"
    if [[ "${FIZGIG_UPDATE:-0}" == "1" ]]; then
      echo "[fizgig] updating repo to $FIZGIG_REPO_REF from $FIZGIG_REPO_URL" >> /fizgig_setup.log
      git -C "$FIZGIG_DIR" remote set-url origin "$FIZGIG_REPO_URL" >> /fizgig_setup.log 2>&1 || true
      if ! git -C "$FIZGIG_DIR" fetch --depth 1 origin "$FIZGIG_REPO_REF" >> /fizgig_setup.log 2>&1 \
         || ! git -C "$FIZGIG_DIR" reset --hard FETCH_HEAD >> /fizgig_setup.log 2>&1; then
        echo "[fizgig][warn] git update failed (possible volume corruption); attempting in-place reset" >> /fizgig_setup.log
        git -C "$FIZGIG_DIR" fetch --depth 1 origin "$FIZGIG_REPO_REF" >> /fizgig_setup.log 2>&1 || true
        git -C "$FIZGIG_DIR" checkout -f -B "$FIZGIG_REPO_REF" FETCH_HEAD >> /fizgig_setup.log 2>&1 || true
      fi
    else
      echo "[fizgig] update disabled; keeping current checkout" >> /fizgig_setup.log
    fi
  else
    echo "[fizgig] setting up repo ($FIZGIG_REPO_REF) from $FIZGIG_REPO_URL" >> /fizgig_setup.log
    # If directory already exists (e.g. user_data/ created by model_sync), initialize git in-place
    # instead of bare git clone which fails on non-empty directories.
    if [[ -d "$FIZGIG_DIR" ]]; then
      git -C "$FIZGIG_DIR" init >> /fizgig_setup.log 2>&1 || true
      git -C "$FIZGIG_DIR" remote add origin "$FIZGIG_REPO_URL" >> /fizgig_setup.log 2>&1 || git -C "$FIZGIG_DIR" remote set-url origin "$FIZGIG_REPO_URL" >> /fizgig_setup.log 2>&1 || true
      git -C "$FIZGIG_DIR" fetch --depth 1 origin "$FIZGIG_REPO_REF" >> /fizgig_setup.log 2>&1 || true
      git -C "$FIZGIG_DIR" checkout -f -B "$FIZGIG_REPO_REF" FETCH_HEAD >> /fizgig_setup.log 2>&1 || true
    else
      git clone --depth 1 --branch "$FIZGIG_REPO_REF" "$FIZGIG_REPO_URL" "$FIZGIG_DIR" >> /fizgig_setup.log 2>&1 || true
    fi
  fi

  if [[ ! -f "$FIZGIG_DIR/fizgig.py" ]]; then
    echo "[fizgig][error] fizgig.py not found in $FIZGIG_DIR" >> /fizgig_setup.log
    rm -f "$lock_file" 2>/dev/null || true
    set -e
    return 1
  fi
  local new_commit="$(git -C "$FIZGIG_DIR" rev-parse HEAD 2>/dev/null || echo "none")"

  # 2. Virtual environment setup (isolated venv reusing system CUDA 13 torch without re-downloading)
  local venv_needed=0
  if [[ ! -d "$FIZGIG_VENV" || ! -f "$FIZGIG_VENV/bin/python" ]]; then
    echo "[fizgig] creating isolated venv at $FIZGIG_VENV" >> /fizgig_setup.log
    python3 -m venv "$FIZGIG_VENV" >> /fizgig_setup.log 2>&1 || true
    venv_needed=1
  else
    echo "[fizgig] reusing existing venv at $FIZGIG_VENV" >> /fizgig_setup.log
    if [[ -f "$FIZGIG_VENV/pyvenv.cfg" ]]; then
      sed -i 's/include-system-site-packages = true/include-system-site-packages = false/' "$FIZGIG_VENV/pyvenv.cfg" 2>/dev/null || true
    fi
  fi

  # Symlink system PyTorch & CUDA packages into isolated venv (zero download, CUDA 13 retained)
  # NOTE: .dist-info directories MUST be copied (not symlinked) so Rust-based uv detects
  # packages as already installed and skips re-resolving/re-downloading 3GB+ of PyTorch wheels.
  echo "[fizgig] linking system CUDA 13 PyTorch packages into isolated venv..." >> /fizgig_setup.log
  FIZGIG_VENV="$FIZGIG_VENV" python3 - <<'PY' >> /fizgig_setup.log 2>&1
import os, sys, glob, shutil
from pathlib import Path

target_site = None
venv_dir = os.environ.get("FIZGIG_VENV", "/workspace/Fizgig/venv")
for d in Path(venv_dir).glob("lib/python*/site-packages"):
    if d.is_dir():
        target_site = d
        break

if not target_site:
    print("[fizgig][error] could not locate venv site-packages directory")
    sys.exit(0)

target_site.mkdir(parents=True, exist_ok=True)

# Find system site-packages containing torch
sys_site = None
for c in ["/usr/local/lib/python3.12/dist-packages", "/usr/local/lib/python3.11/dist-packages", "/usr/lib/python3/dist-packages"]:
    if os.path.isdir(os.path.join(c, "torch")):
        sys_site = c
        break

if not sys_site:
    try:
        import torch
        sys_site = str(Path(torch.__file__).parent.parent)
    except Exception:
        sys_site = "/usr/local/lib/python3.12/dist-packages"

patterns = [
    "torch", "torch-*.dist-info", "torchgen*", "functorch*",
    "torchvision*", "torchaudio*", "torchcodec*", "sageattention*",
    "nvidia*", "triton*", "cuda*", "cublas*", "cudnn*", "caffe2*",
    "filelock*", "fsspec*", "jinja2*", "networkx*", "sympy*", "typing_extensions*", "mpmath*"
]

# Clean up legacy non-torch symlinks and dist-infos so uv has full control over them
for legacy_pat in ["hf_transfer*", "hf-transfer*", "huggingface_hub*", "torchsde*"]:
    for dst in target_site.glob(legacy_pat):
        if dst.is_symlink() or dst.is_file():
            dst.unlink(missing_ok=True)
        elif dst.is_dir() and dst.name.endswith((".dist-info", ".egg-info")):
            shutil.rmtree(dst, ignore_errors=True)

# Also ensure any other non-torch symlinks are removed
for item in target_site.iterdir():
    if item.is_symlink():
        if not any(item.match(p) for p in patterns):
            item.unlink(missing_ok=True)

# 1. Clean stale/broken packages or symlinks in target_site that do not match sys_site
for pat in patterns:
    for dst in target_site.glob(pat):
        if dst.name.endswith((".dist-info", ".egg-info")):
            if dst.is_dir() and not dst.is_symlink():
                shutil.rmtree(dst, ignore_errors=True)
            else:
                dst.unlink(missing_ok=True)
        else:
            if dst.is_symlink():
                try:
                    target = os.readlink(str(dst))
                    if not target.startswith(sys_site):
                        dst.unlink(missing_ok=True)
                except OSError:
                    dst.unlink(missing_ok=True)
            elif dst.is_dir():
                shutil.rmtree(dst, ignore_errors=True)
            elif dst.is_file():
                dst.unlink(missing_ok=True)

# 2. Copy .dist-info so uv & pip detect packages as already installed; symlink code directories/files
copied_dist_info = 0
linked_pkgs = 0
top_levels = set()

for pat in patterns:
    for src in glob.glob(os.path.join(sys_site, pat)):
        name = os.path.basename(src)
        dst = target_site / name
        try:
            if name.endswith((".dist-info", ".egg-info")):
                if os.path.isdir(src):
                    shutil.copytree(src, dst, dirs_exist_ok=True)
                    copied_dist_info += 1
                record = Path(src) / "RECORD"
                if record.exists():
                    for line in record.read_text(encoding="utf-8", errors="ignore").splitlines():
                        part = line.split(",", 1)[0].split("/")[0].strip()
                        if part and not part.endswith((".dist-info", ".egg-info")) and part != "..":
                            top_levels.add(part)
            else:
                top_levels.add(name)
        except Exception as e:
            print(f"[fizgig][warn] could not link/copy {name}: {e}")

for name in sorted(top_levels):
    src = Path(sys_site) / name
    dst = target_site / name
    if src.exists():
        if dst.is_symlink():
            try:
                target = os.readlink(str(dst))
                if not target.startswith(sys_site):
                    dst.unlink(missing_ok=True)
            except OSError:
                dst.unlink(missing_ok=True)
        if not dst.exists() and not dst.is_symlink():
            try:
                dst.symlink_to(src)
                linked_pkgs += 1
            except Exception as e:
                print(f"[fizgig][warn] could not link {name}: {e}")

print(f"[fizgig] linked {linked_pkgs} packages and copied {copied_dist_info} dist-info entries from system into isolated venv")
PY

  # 3. Dependencies installation (only if venv created or repo updated or not marked prepared)
  local functorch_present=0
  for d in "$FIZGIG_VENV"/lib/python*/site-packages/functorch; do
    if [[ -d "$d" ]]; then functorch_present=1; break; fi
  done
  local hf_transfer_present=0
  if "$FIZGIG_VENV/bin/python" -c "import hf_transfer" 2>/dev/null; then
    hf_transfer_present=1
  fi
  local core_deps_present=0
  if "$FIZGIG_VENV/bin/python" -c "import diffusers, transformers" 2>/dev/null; then
    core_deps_present=1
  fi

  if [[ "$venv_needed" == "1" || "$old_commit" != "$new_commit" || ! -f "$FIZGIG_DIR/.prepared" || ! -f "$FIZGIG_VENV/.isolated_torch_linked" || "$functorch_present" != "1" || "$hf_transfer_present" != "1" || "$core_deps_present" != "1" ]]; then
    echo "[fizgig] ensuring pip, uv, wheel, and setuptools in venv..." >> /fizgig_setup.log
    "$FIZGIG_VENV/bin/python" -m pip install --upgrade pip uv wheel setuptools >> /fizgig_setup.log 2>&1 || true

    if [[ -f "$FIZGIG_DIR/requirements.txt" ]]; then
      echo "[fizgig] installing requirements into isolated venv..." >> /fizgig_setup.log
      local tmp_req="$FIZGIG_DIR/requirements.no-torch.txt"
      # Strip --extra-index-url and system-provided PyTorch/CUDA packages so we retain base image CUDA 13 PyTorch
      grep -E -v '^\s*(torchvision|torchaudio|torchcodec|torchsde|torch|triton(-windows)?)\b|^\s*--(extra-)?index-url' "$FIZGIG_DIR/requirements.txt" > "$tmp_req" 2>/dev/null || cp "$FIZGIG_DIR/requirements.txt" "$tmp_req"
      # Ensure hf_transfer is installed for fast downloads and HF_HUB_ENABLE_HF_TRANSFER compatibility
      grep -q -E "^hf[-_]transfer" "$tmp_req" 2>/dev/null || echo "hf_transfer" >> "$tmp_req"

      local constraint_args=()
      local fizgig_constraint="$FIZGIG_DIR/constraints.torch.txt"
      if [[ -f "${DEFAULT_PYTHON_CONSTRAINTS:-/etc/pip/constraints.txt}" ]]; then
        grep -E '^(torch|torchvision|torchaudio|torchcodec)\b' "${DEFAULT_PYTHON_CONSTRAINTS:-/etc/pip/constraints.txt}" > "$fizgig_constraint" 2>/dev/null || true
        if [[ -s "$fizgig_constraint" ]]; then
          constraint_args=(--constraint "$fizgig_constraint")
        fi
      fi

      export UV_LINK_MODE="copy"

      local install_ok=0
      if env -u UV_EXTRA_INDEX_URL -u PIP_EXTRA_INDEX_URL UV_CONSTRAINT="${fizgig_constraint:-}" UV_BUILD_CONSTRAINT="${fizgig_constraint:-}" PIP_CONSTRAINT="${fizgig_constraint:-}" PIP_BUILD_CONSTRAINT="${fizgig_constraint:-}" DISABLE_CUDA=1 \
          "$FIZGIG_VENV/bin/python" -m uv pip install \
            --link-mode=copy \
            --index-strategy unsafe-best-match \
            "${constraint_args[@]}" \
            -r "$tmp_req" >> /fizgig_setup.log 2>&1; then
        echo "[fizgig] dependencies installed successfully via uv pip" >> /fizgig_setup.log
        install_ok=1
      else
        echo "[fizgig][warn] uv pip install failed, attempting pip fallback..." >> /fizgig_setup.log
        if env -u UV_EXTRA_INDEX_URL PIP_CONSTRAINT="${fizgig_constraint:-}" PIP_BUILD_CONSTRAINT="${fizgig_constraint:-}" DISABLE_CUDA=1 \
          "$FIZGIG_VENV/bin/python" -m pip install \
            --no-build-isolation \
            "${constraint_args[@]}" \
            -r "$tmp_req" >> /fizgig_setup.log 2>&1; then
          echo "[fizgig] dependencies installed successfully via pip fallback" >> /fizgig_setup.log
          install_ok=1
        else
          echo "[fizgig][error] both uv and pip dependency installation failed!" >> /fizgig_setup.log
        fi
      fi

      if [[ "$install_ok" == "1" ]]; then
        touch "$FIZGIG_VENV/.isolated_torch_linked"
      else
        echo "[fizgig][error] dependency installation failed; aborting preparation" >> /fizgig_setup.log
        rm -f "$lock_file" 2>/dev/null || true
        set -e
        return 1
      fi
    fi
  else
    echo "[fizgig] isolated venv and requirements already up to date (${new_commit:0:7})" >> /fizgig_setup.log
  fi

  # 4. Patch Fizgig sources, migrate any loose workspace directories, and sync ComfyUI models
  echo "[fizgig] configuring shared ComfyUI models and patching download hooks..." >> /fizgig_setup.log
  run_model_sync

  if is_fizgig_venv_healthy; then
    touch "$FIZGIG_VENV/.isolated_torch_linked"
    touch "$FIZGIG_DIR/.prepared"
    touch /tmp/fizgig_prep.done
    echo "[fizgig] preparation complete and verified." >> /fizgig_setup.log
  else
    echo "[fizgig][error] preparation finished but venv health check failed (missing dependencies)." >> /fizgig_setup.log
    rm -f "/tmp/fizgig_prep.done" "$FIZGIG_DIR/.prepared" "$FIZGIG_VENV/.isolated_torch_linked" "$lock_file" 2>/dev/null || true
    set -e
    return 1
  fi
  rm -f "$lock_file" 2>/dev/null || true
  set -e
  return 0
}

# --- Start JupyterLab and Filebrowser early ---
(
  cd /
  jupyter lab \
    --ip=0.0.0.0 \
    --port=8888 \
    --no-browser \
    --allow-root \
    --NotebookApp.allow_origin='*' \
    --ServerApp.token='' \
    --ServerApp.password='' \
    --FileContentsManager.preferred_dir=/workspace \
    --FileContentsManager.delete_to_trash=False \
    --ServerApp.terminado_settings='{"shell_command":["/bin/bash","-l"]}' \
    &> /jupyter.log &
)

FILEBROWSER_BRANDING_DIR="${FILEBROWSER_BRANDING_DIR:-/scripts/filebrowser_branding}"
FILEBROWSER_DB="${FILEBROWSER_DB:-/tmp/filebrowser.db}"
if [[ -d "$FILEBROWSER_BRANDING_DIR" ]]; then
  echo "[filebrowser] custom branding enabled from $FILEBROWSER_BRANDING_DIR"
  if [[ ! -f "$FILEBROWSER_DB" ]]; then
    filebrowser -d "$FILEBROWSER_DB" config init --auth.method=noauth --address=0.0.0.0 --port=8080 --root=/workspace/ >/dev/null 2>&1 || true
    filebrowser -d "$FILEBROWSER_DB" users add admin "comfywork-noauth-admin" --perm.admin --viewMode=mosaic --hideDotfiles >/dev/null 2>&1 || true
  fi
  filebrowser -d "$FILEBROWSER_DB" users update admin --hideDotfiles >/dev/null 2>&1 || true
  filebrowser -d "$FILEBROWSER_DB" config set \
    --auth.method=noauth \
    --branding.name "FileBrowser" \
    --branding.files "$FILEBROWSER_BRANDING_DIR" \
    --branding.theme dark \
    --branding.disableExternal \
    --branding.disableUsedPercentage=false \
    --hideDotfiles >/dev/null 2>&1 || true
  filebrowser -d "$FILEBROWSER_DB" --address=0.0.0.0 --port=8080 --root=/workspace/ --noauth &
else
  echo "[filebrowser][warn] branding directory not found: $FILEBROWSER_BRANDING_DIR"
  filebrowser -d "$FILEBROWSER_DB" --address=0.0.0.0 --port=8080 --root=/workspace/ --noauth &
fi
ensure_nginx_started || true

if [[ "${NGINX_STARTED:-0}" == "1" ]]; then
  echo "JupyterLab and Filebrowser started; nginx up."
else
  echo "JupyterLab and Filebrowser started; nginx failed to start."
fi

# --- Helper: update repo + pip if changed ---
update_and_install_requirements() {
  cd "$1" || return
  local old="$(git rev-parse HEAD 2>/dev/null || echo)"
  GIT_TERMINAL_PROMPT=0 git pull --ff-only --quiet 2>/dev/null || GIT_TERMINAL_PROMPT=0 git pull --ff-only 2>/dev/null || true
  local new="$(git rev-parse HEAD 2>/dev/null || echo)"
  if [[ "$old" != "$new" && -f requirements.txt ]]; then
    if git diff --quiet "$old" "$new" -- requirements.txt 2>/dev/null; then
      echo "[deps] requirements.txt unchanged in $(basename "$1"); skipping reinstall"
    else
      echo "[deps] requirements.txt updated in $(basename "$1"); reinstalling packages"
      pip_install_requirements "$VIRTUAL_ENV/bin/python" requirements.txt
    fi
  fi
}

update_comfyui_core() {
  local target_dir="$1"
  cd "$target_dir" || return
  local old="$(git rev-parse HEAD 2>/dev/null || echo)"

  # Restore default_workflow.json if patched locally so git pull/checkout stays clean.
  git checkout -- default_workflow.json 2>/dev/null || true

  if [[ "${NIGHTLY_COMFYUI:-0}" == "1" ]]; then
    local remote_master=""
    remote_master="$(GIT_TERMINAL_PROMPT=0 git ls-remote origin refs/heads/master 2>/dev/null | awk '{print $1}' | head -n 1 || true)"
    if [[ -n "$remote_master" && "$old" == "$remote_master" ]]; then
      echo "[updates] ComfyUI core already at latest master (${old:0:7}); skipping fetch"
    else
      echo "[updates] NIGHTLY_COMFYUI=1; fetching latest ComfyUI master commit..."
      GIT_TERMINAL_PROMPT=0 git fetch --depth 1 origin master --quiet 2>/dev/null || GIT_TERMINAL_PROMPT=0 git fetch origin master 2>/dev/null || true
      git checkout -B master FETCH_HEAD 2>/dev/null || git reset --hard FETCH_HEAD 2>/dev/null || true
    fi
  else
    local latest_tag=""
    latest_tag="$(GIT_TERMINAL_PROMPT=0 git ls-remote --tags --refs origin 'v[0-9]*' 2>/dev/null | awk -F'refs/tags/' 'NF>1{print $2}' | sort -V | tail -n 1 || true)"
    if [[ -z "$latest_tag" ]]; then
      latest_tag="$(git tag -l 'v[0-9]*' | sort -V | tail -n 1 2>/dev/null || true)"
    fi
    if [[ -z "$latest_tag" ]]; then
      latest_tag="$(git tag -l 'v*' | sort -V | tail -n 1 2>/dev/null || true)"
    fi

    if [[ -n "$latest_tag" ]]; then
      local local_tag_sha=""
      local_tag_sha="$(git rev-parse -q --verify "refs/tags/${latest_tag}^{commit}" 2>/dev/null || true)"
      if [[ -n "$local_tag_sha" && "$old" == "$local_tag_sha" ]]; then
        echo "[updates] ComfyUI core already on latest stable tag ${latest_tag} (${old:0:7}); skipping fetch"
      else
        echo "[updates] Updating ComfyUI core to latest stable tag: ${latest_tag}"
        GIT_TERMINAL_PROMPT=0 git fetch --depth 1 origin "refs/tags/${latest_tag}:refs/tags/${latest_tag}" --quiet 2>/dev/null \
          || GIT_TERMINAL_PROMPT=0 git fetch --tags origin 2>/dev/null || true
        git checkout -f "$latest_tag" --quiet 2>/dev/null || git checkout -f "$latest_tag" 2>/dev/null || true
      fi
    else
      echo "[updates][warn] Could not determine latest tag; keeping current version"
    fi
  fi

  local new="$(git rev-parse HEAD 2>/dev/null || echo)"
  if [[ -f requirements.txt ]]; then
    local need_install=0
    if [[ "$old" != "$new" ]]; then
      if ! git diff --quiet "$old" "$new" -- requirements.txt 2>/dev/null; then
        echo "[deps] requirements.txt updated in ComfyUI core; installing packages"
        need_install=1
      fi
    fi
    if [[ "$need_install" -eq 0 ]]; then
      # Verify that ComfyUI core requirements (excluding torch stack) are satisfied in venv
      if ! "$VIRTUAL_ENV/bin/python" -c '
import sys, importlib.metadata
try:
    from packaging.requirements import Requirement
except ImportError:
    Requirement = None

missing = False
with open("requirements.txt") as f:
    for raw in f:
        line = raw.strip().split("#")[0].strip()
        if not line or line.startswith(("-", "http", "git+")):
            continue
        if Requirement:
            try:
                req = Requirement(line)
                name = req.name.lower()
                if name in {"torch", "torchvision", "torchaudio", "triton"}:
                    continue
                ver = importlib.metadata.version(req.name)
                if req.specifier and not req.specifier.contains(ver, prereleases=True):
                    missing = True
                    break
            except Exception:
                missing = True
                break
        else:
            pkg = line.split("==")[0].split(">=")[0].split("<=")[0].strip()
            if pkg.lower() in {"torch", "torchvision", "torchaudio", "triton"}:
                continue
            try:
                importlib.metadata.version(pkg)
            except Exception:
                missing = True
                break
if missing:
    sys.exit(1)
' 2>/dev/null; then
        echo "[deps] ComfyUI core requirements not fully satisfied in venv; installing packages"
        need_install=1
      else
        echo "[deps] ComfyUI core requirements already satisfied in venv; skipping reinstall"
      fi
    fi

    if [[ "$need_install" -eq 1 ]]; then
      install_comfyui_core_requirements "$VIRTUAL_ENV/bin/python" requirements.txt || true
    fi
  fi
}

update_custom_nodes_parallel() {
  local nodes_root="$1"
  [[ -d "$nodes_root" ]] || return 0

  local status_dir
  status_dir="$(mktemp -d /tmp/comfy-node-updates.XXXXXX)"
  local pids=()
  local repo_dirs=()

  for d in "$nodes_root"/*/; do
    [[ -d "$d/.git" ]] || continue
    repo_dirs+=("$d")
    local idx="${#repo_dirs[@]}"
    (
      local old_sha new_sha
      if ! git -C "$d" symbolic-ref -q HEAD >/dev/null 2>&1; then
        local def_b
        def_b="$(git -C "$d" rev-parse --abbrev-ref origin/HEAD 2>/dev/null | sed 's@^origin/@@')"
        [[ -z "$def_b" || "$def_b" == "HEAD" ]] && def_b="main"
        git -C "$d" checkout "$def_b" 2>/dev/null || git -C "$d" checkout master 2>/dev/null || true
      fi
      old_sha="$(git -C "$d" rev-parse HEAD 2>/dev/null || echo)"
      GIT_TERMINAL_PROMPT=0 git -C "$d" pull --ff-only --quiet 2>/dev/null || true
      new_sha="$(git -C "$d" rev-parse HEAD 2>/dev/null || echo)"
      printf '%s\t%s\t%s\n' "$d" "$old_sha" "$new_sha" > "$status_dir/$idx.status"
    ) &
    pids+=("$!")
  done

  if [[ "${#pids[@]}" -eq 0 ]]; then
    rm -rf "$status_dir"
    return 0
  fi

  echo "[nodes] checking ${#pids[@]} custom node repositories in parallel..."
  for pid in "${pids[@]}"; do
    wait "$pid" 2>/dev/null || true
  done

  local updated_count=0
  local up_to_date_count=0
  local manager_updated=0
  local f d old_sha new_sha node_name

  for f in "$status_dir"/*.status; do
    [[ -f "$f" ]] || continue
    IFS=$'\t' read -r d old_sha new_sha < "$f"
    node_name="$(basename "$d")"
    if [[ -n "$old_sha" && -n "$new_sha" && "$old_sha" != "$new_sha" ]]; then
      updated_count=$((updated_count + 1))
      echo "[nodes] updated ${node_name} (${old_sha:0:7} -> ${new_sha:0:7})"
      case "${node_name,,}" in
        comfyui-manager) manager_updated=1 ;;
      esac
      if [[ -f "$d/requirements.txt" ]]; then
        if git -C "$d" diff --quiet "$old_sha" "$new_sha" -- requirements.txt 2>/dev/null; then
          echo "[deps] requirements.txt unchanged in ${node_name}; skipping reinstall"
        else
          echo "[deps] requirements.txt updated in ${node_name}; installing packages"
          pip_install_requirements "$VIRTUAL_ENV/bin/python" "$d/requirements.txt" || true
        fi
      fi
    else
      up_to_date_count=$((up_to_date_count + 1))
    fi
  done

  rm -rf "$status_dir"
  if [[ "$manager_updated" -eq 1 ]]; then
    patch_legacy_manager_blacklist_guard || true
  fi
  echo "[nodes] custom nodes check complete (${updated_count} updated, ${up_to_date_count} already up-to-date)"
}

migrate_manager_settings() {
  # Move legacy ComfyUI-Manager settings into the new shared __manager directory.
  local roots=("/workspace/ComfyUI" "/Comfy")
  for root in "${roots[@]}"; do
    local legacy="$root/user/default/ComfyUI-Manager"
    local target="$root/user/__manager"
    if [[ -d "$legacy" ]]; then
      mkdir -p "$target"
      rsync -a "$legacy"/ "$target"/
      rm -rf "$legacy"
      echo "[manager] migrated settings from $legacy to $target"
    fi
  done
}

cleanup_legacy_manager() {
  if [[ "${NEW_MANAGER:-0}" != "1" ]]; then
    echo "[manager] NEW_MANAGER!=1; keeping legacy manager nodes"
    return 0
  fi
  local roots=("/workspace/ComfyUI" "/Comfy")
  for root in "${roots[@]}"; do
    for name in "comfyui-manager" "ComfyUI-Manager"; do
      local target="$root/custom_nodes/$name"
      if [[ -d "$target" ]]; then
        rm -rf "$target"
        echo "[manager] removed legacy custom_nodes/$name"
      fi
    done
  done
}

ensure_manager_policy_files() {
  local roots=("/workspace/ComfyUI" "/Comfy")
  local rel_paths=("user/__manager")

  for root in "${roots[@]}"; do
    [[ -d "$root" ]] || continue
    for rel in "${rel_paths[@]}"; do
      local manager_dir="$root/$rel"
      local blacklist_file="$manager_dir/pip_blacklist.list"
      local auto_fix_file="$manager_dir/pip_auto_fix.list"
      local config_file="$manager_dir/config.ini"
      mkdir -p "$manager_dir"
      if [[ ! -f "$config_file" && -f "/Comfy/user/__manager/config.ini" ]]; then
        cp "/Comfy/user/__manager/config.ini" "$config_file"
      elif [[ ! -f "$config_file" && -f "/config.ini" ]]; then
        cp "/config.ini" "$config_file"
      fi

      MANAGER_BLACKLIST_FILE="$blacklist_file" python - <<'PY'
from pathlib import Path
import os

blacklist_path = Path(os.environ["MANAGER_BLACKLIST_FILE"])
required = [
    "torch",
    "torchvision",
    "torchaudio",
    "torchsde",
    "onnxruntime-gpu",
    "onnxruntime_gpu",
    "torchcodec",
    "nunchaku",
    "sageattention",
]

existing = []
seen = set()
if blacklist_path.exists():
    existing = blacklist_path.read_text(encoding="utf-8").splitlines()
    seen = {line.strip().lower() for line in existing if line.strip()}

for pkg in required:
    if pkg.lower() not in seen:
        existing.append(pkg)
        seen.add(pkg.lower())

blacklist_path.write_text(
    "".join(f"{line.rstrip()}\n" for line in existing if line.strip()),
    encoding="utf-8",
)
PY
      MANAGER_CONFIG_FILE="$config_file" MANAGER_USE_UV="${MANAGER_USE_UV:-1}" MANAGER_NIGHTLY_COMFYUI="${NIGHTLY_COMFYUI:-0}" python - <<'PY'
from pathlib import Path
import configparser
import os

config_path = Path(os.environ["MANAGER_CONFIG_FILE"])
desired_uv_raw = os.environ.get("MANAGER_USE_UV", "1").strip().lower()
desired_uv = "true" if desired_uv_raw in {"1", "true", "yes", "on"} else "false"

nightly_raw = os.environ.get("MANAGER_NIGHTLY_COMFYUI", "0").strip().lower()
desired_update_policy = "nightly-comfyui" if nightly_raw in {"1", "true", "yes", "on"} else "stable-comfyui"

config = configparser.ConfigParser(strict=False)
if config_path.exists():
    config.read(config_path, encoding="utf-8")

if "default" not in config:
    config["default"] = {}

changed = False
current_uv = config["default"].get("use_uv", "").strip().lower()
if current_uv != desired_uv:
    config["default"]["use_uv"] = desired_uv
    changed = True

current_policy = config["default"].get("update_policy", "").strip().lower()
if current_policy != desired_update_policy:
    config["default"]["update_policy"] = desired_update_policy
    changed = True

for key, val in [
    ("allow_flagged_nodepack_install", "true"),
    ("allow_git_url_install", "true"),
    ("allow_pip_install", "true"),
    ("network_mode", "personal_cloud"),
    ("security_level", "weak"),
]:
    if config["default"].get(key, "").strip().lower() != val:
        config["default"][key] = val
        changed = True

if changed:
    with config_path.open("w", encoding="utf-8") as fh:
        config.write(fh)
    print(f"[manager] updated {config_path} (use_uv={desired_uv}, update_policy={desired_update_policy}, security_level=weak, network_mode=personal_cloud)")
PY
      MANAGER_AUTO_FIX_FILE="$auto_fix_file" python - <<'PY'
from pathlib import Path
import os
import re

auto_fix_path = Path(os.environ["MANAGER_AUTO_FIX_FILE"])
if not auto_fix_path.exists():
    raise SystemExit(0)

protected = {
    "torch",
    "torchvision",
    "torchaudio",
    "torchsde",
    "onnxruntime-gpu",
    "onnxruntime_gpu",
    "torchcodec",
    "nunchaku",
    "sageattention",
}

pattern = re.compile(r"^\s*([A-Za-z0-9_.-]+)")
kept = []
removed = []

for raw in auto_fix_path.read_text(encoding="utf-8").splitlines():
    stripped = raw.strip()
    if not stripped:
        continue
    if stripped.startswith("#"):
        kept.append(stripped)
        continue

    match = pattern.match(stripped)
    normalized = match.group(1).lower().replace("-", "_") if match else ""
    if "+" in stripped or normalized in protected:
        removed.append(stripped)
        continue

    kept.append(stripped)

if removed:
    auto_fix_path.write_text(
        "".join(f"{line}\n" for line in kept),
        encoding="utf-8",
    )
    print(f"[manager] removed incompatible pip_auto_fix entries from {auto_fix_path}")
PY
    done
  done
}

patch_legacy_manager_blacklist_guard() {
  local roots=("/workspace/ComfyUI" "/Comfy")
  for root in "${roots[@]}"; do
    [[ -d "$root" ]] || continue
    for manager_dir in "$root/custom_nodes/ComfyUI-Manager" "$root/custom_nodes/comfyui-manager"; do
      local prestartup_target="$manager_dir/prestartup_script.py"
      if [[ -f "$prestartup_target" ]]; then
        MANAGER_PRESTARTUP_SCRIPT="$prestartup_target" python - <<'PY'
from pathlib import Path
import os

path = Path(os.environ["MANAGER_PRESTARTUP_SCRIPT"])
text = path.read_text(encoding="utf-8")

if "skip protected forced pip installation" in text:
    raise SystemExit(0)

needle = """                    if script[1] == \"#FORCE\":\n                        del script[1]\n                    else:\n                        if 'pip' in script[1:] and 'install' in script[1:] and is_installed(script[-1]):\n                            continue\n"""
replacement = """                    if script[1] == \"#FORCE\":\n                        del script[1]\n                        if 'pip' in script[1:] and 'install' in script[1:] and is_installed(script[-1]):\n                            print(f\"[ComfyUI-Manager] skip protected forced pip installation: '{script[-1]}'\")\n                            continue\n                    else:\n                        if 'pip' in script[1:] and 'install' in script[1:] and is_installed(script[-1]):\n                            continue\n"""

if needle not in text:
    raise SystemExit(0)

path.write_text(text.replace(needle, replacement, 1), encoding="utf-8")
print(f"[manager] patched protected forced pip installs in {path}")
PY
      fi

      local manager_core_target="$manager_dir/glob/manager_core.py"
      if [[ -f "$manager_core_target" ]]; then
        MANAGER_CORE_SCRIPT="$manager_core_target" python - <<'PY'
from pathlib import Path
import os

path = Path(os.environ["MANAGER_CORE_SCRIPT"])
text = path.read_text(encoding="utf-8")
patched = False

needle_class = """                        clean_package_name = package_name.split('#')[0].strip()\n                        install_cmd = manager_util.make_pip_cmd([\"install\", clean_package_name])\n                        if clean_package_name != \"\" and not clean_package_name.startswith('#'):\n                            res = res and try_install_script(url, repo_path, install_cmd, instant_execution=instant_execution)\n"""
replacement_class = """                        clean_package_name = package_name.split('#')[0].strip()\n                        if clean_package_name != \"\" and not clean_package_name.startswith('#'):\n                            if is_blacklisted(clean_package_name):\n                                print(f\"[ComfyUI-Manager] skip blacklisted instant pip installation: '{clean_package_name}'\")\n                                continue\n                            install_cmd = manager_util.make_pip_cmd([\"install\", clean_package_name])\n                            res = res and try_install_script(url, repo_path, install_cmd, instant_execution=instant_execution)\n"""
if needle_class in text:
    text = text.replace(needle_class, replacement_class, 1)
    patched = True

needle_module = """                    if package_name and not package_name.startswith('#'):\n                        if '--index-url' in package_name:\n                            s = package_name.split('--index-url')\n                            install_cmd = manager_util.make_pip_cmd([\"install\", s[0].strip(), '--index-url', s[1].strip()])\n                        else:\n                            install_cmd = manager_util.make_pip_cmd([\"install\", package_name])\n\n                        if package_name.strip() != \"\" and not package_name.startswith('#'):\n                            try_install_script(url, repo_path, install_cmd, instant_execution=instant_execution)\n"""
replacement_module = """                    if package_name and not package_name.startswith('#'):\n                        clean_package_name = package_name.strip()\n                        if clean_package_name != \"\":\n                            if is_blacklisted(clean_package_name):\n                                print(f\"[ComfyUI-Manager] skip blacklisted instant pip installation: '{clean_package_name}'\")\n                                continue\n                            if '--index-url' in package_name:\n                                s = package_name.split('--index-url')\n                                install_cmd = manager_util.make_pip_cmd([\"install\", s[0].strip(), '--index-url', s[1].strip()])\n                            else:\n                                install_cmd = manager_util.make_pip_cmd([\"install\", package_name])\n\n                            try_install_script(url, repo_path, install_cmd, instant_execution=instant_execution)\n"""
if needle_module in text:
    text = text.replace(needle_module, replacement_module, 1)
    patched = True

if not patched:
    raise SystemExit(0)

path.write_text(text, encoding="utf-8")
print(f"[manager] patched instant pip blacklist guard in {path}")
PY
      fi
    done
  done
}

cleanup_legacy_manager_settings_dir() {
  local roots=("/workspace/ComfyUI" "/Comfy")
  for root in "${roots[@]}"; do
    [[ -d "$root" ]] || continue
    local new_dir="$root/user/__manager"
    local legacy_dir="$root/user/default/ComfyUI-Manager"
    if [[ -d "$new_dir" && -d "$legacy_dir" ]]; then
      rm -rf "$legacy_dir"
      echo "[manager] removed legacy manager settings dir at $legacy_dir"
    fi
  done
}

# # --- One-shot: pre_start (only if /Comfy exists) ---
# if [[ -d /Comfy ]]; then
#   if [[ -n "${COMFYUI_BACKUP-}" ]]; then
#     jq --arg v "$COMFYUI_BACKUP" \
#       '."downloaderbackup.repo_name" = $v' \
#       /Comfy/user/default/comfy.settings.json \
#       > /Comfy/user/default/tmp.settings.json
#     mv /Comfy/user/default/tmp.settings.json /Comfy/user/default/comfy.settings.json

#     rm -rf /tmp/comfy_course_tmp
#     git clone https://github.com/jnxmx/comfycourse_json.git /tmp/comfy_course_tmp
#     mkdir -p /Comfy/user/default/workflows
#     rm -rf /Comfy/user/default/workflows/comfy_course
#     mv /tmp/comfy_course_tmp /Comfy/user/default/workflows/comfy_course
#     rm -rf /Comfy/user/default/workflows/comfy_course/.git
#     echo "✅ comfy_course restored to /Comfy/user/default/workflows/comfy_course"
#   else
#     echo "COMFYUI_BACKUP not set/valid; skipping comfy_course restore."
#   fi
# else
#   echo "Second start (no /Comfy)."
# fi

## moved below backup restore to avoid being overwritten

COMFY_VENV_ARCHIVE="${COMFY_VENV_ARCHIVE:-/workspace/.comfy_venv.tar.lz4}"
COMFY_VENV_STAMP_FILE="${COMFY_VENV_STAMP_FILE:-/workspace/.comfy_venv.stamp}"
COMFY_VENV_SAVE_LOCK_DIR="/tmp/comfy_venv_save.lock.d"
COMFY_VENV_SAVED_FP_FILE="/tmp/.comfy_venv_saved_fp"

comfy_venv_system_python() {
  if [[ -x /usr/bin/python3 ]]; then
    echo /usr/bin/python3
  else
    command -v python3
  fi
}

comfy_venv_base_stamp() {
  local sys_py
  sys_py="$(comfy_venv_system_python)"
  "$sys_py" - <<'PY'
import hashlib, os, sys
from pathlib import Path

sys_site = None
for c in [
    f"/usr/local/lib/python{sys.version_info.major}.{sys.version_info.minor}/dist-packages",
    "/usr/local/lib/python3.12/dist-packages",
    "/usr/lib/python3/dist-packages",
]:
    if os.path.isdir(os.path.join(c, "torch")):
        sys_site = Path(c)
        break

try:
    import torch
    torch_ver = getattr(torch, "__version__", "unknown")
except Exception:
    torch_ver = "none"

c_path = Path(os.environ.get("PIP_CONSTRAINT") or "/etc/pip/constraints.txt")
c_hash = hashlib.sha256(c_path.read_bytes()).hexdigest()[:16] if c_path.is_file() else "none"

pkg_hasher = hashlib.sha256()
if sys_site and sys_site.is_dir():
    names = sorted(
        p.name for p in sys_site.iterdir()
        if p.name.endswith((".dist-info", ".egg-info")) and not p.name.startswith("pip-")
    )
    pkg_hasher.update("\n".join(names).encode("utf-8"))

print(f"schema=v2|py{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}|torch={torch_ver}|constraints={c_hash}|syspkgs={pkg_hasher.hexdigest()[:16]}")
PY
}

comfy_venv_dist_fingerprint() {
  local venv_dir="${1:-$VIRTUAL_ENV}"
  local sys_py
  sys_py="$(comfy_venv_system_python)"
  "$sys_py" - "$venv_dir" <<'PY'
import hashlib, sys
from pathlib import Path

venv_dir = Path(sys.argv[1])
h = hashlib.sha256()
sp = next((d for d in sorted(venv_dir.glob("lib/python*/site-packages")) if d.is_dir()), None)
if not sp:
    print("missing")
    raise SystemExit(0)

entries = []
for item in sp.iterdir():
    name = item.name
    if name.endswith((".dist-info", ".egg-info")):
        try:
            st = item.stat()
            entries.append(f"{name}:{st.st_mtime_ns}")
        except OSError:
            entries.append(name)
for entry in sorted(entries):
    h.update((entry + "\n").encode("utf-8"))
h.update(f"count={len(entries)}".encode("utf-8"))
print(h.hexdigest())
PY
}

is_comfy_venv_healthy() {
  local venv_dir="${1:-$VIRTUAL_ENV}"
  local py="$venv_dir/bin/python"
  [[ -x "$py" ]] || return 1
  "$py" -c "import torch" 2>/dev/null || return 1
  if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; then
    "$py" -c "import sys, torch; sys.exit(0 if torch.cuda.is_available() else 1)" 2>/dev/null || return 1
  fi
  return 0
}

seed_isolated_comfy_venv() {
  local venv_dir="${1:-$VIRTUAL_ENV}"
  local sys_py
  sys_py="$(comfy_venv_system_python)"
  echo "Creating venv at $venv_dir…"
  echo "[venv] Creating isolated venv at $venv_dir and seeding preinstalled system packages..."
  rm -rf "$venv_dir"
  "$sys_py" -m venv "$venv_dir"

  "$sys_py" - "$venv_dir" <<'PY'
import os
import shutil
import sys
from pathlib import Path

venv_dir = Path(sys.argv[1])
target_site = next((d for d in sorted(venv_dir.glob("lib/python*/site-packages")) if d.is_dir()), None)
if not target_site:
    print("[venv][error] could not locate venv site-packages directory")
    sys.exit(1)

sys_site = None
for c in [
    f"/usr/local/lib/python{sys.version_info.major}.{sys.version_info.minor}/dist-packages",
    "/usr/local/lib/python3.12/dist-packages",
    "/usr/lib/python3/dist-packages",
]:
    if os.path.isdir(os.path.join(c, "torch")):
        sys_site = Path(c)
        break

if not sys_site:
    try:
        import torch
        sys_site = Path(torch.__file__).resolve().parent.parent
    except Exception:
        sys_site = Path("/usr/local/lib/python3.12/dist-packages")

copied_dist = 0
created_dirs = 0
linked_files = 0
copied_files = 0

COPY_PKG_PREFIXES = ("comfyui", "comfy_", "comfy-")
STATIC_ASSET_DIRS = {"static", "web", "assets", "templates", "frontend", "html", "docs"}

def seed_dir_tree(src_dir: Path, dst_dir: Path, copy_files: bool = False) -> None:
    global created_dirs, linked_files, copied_files
    if dst_dir.is_symlink() or dst_dir.is_file():
        dst_dir.unlink(missing_ok=True)
    dst_dir.mkdir(parents=True, exist_ok=True)
    created_dirs += 1
    for entry in os.scandir(src_dir):
        if entry.name == "__pycache__":
            continue
        dst_entry = dst_dir / entry.name
        if entry.is_dir(follow_symlinks=True):
            # Recursively materialize real dirs at every depth so `uv` uninstalls
            # never hit a symlinked directory (ENOTDIR / os error 20).
            seed_dir_tree(
                Path(entry.path),
                dst_entry,
                copy_files=copy_files or (entry.name.lower() in STATIC_ASSET_DIRS),
            )
        elif not dst_entry.exists() and not dst_entry.is_symlink():
            if copy_files and os.path.exists(entry.path):
                # Materialize real files for static/web packages so aiohttp's
                # `web.static(..., follow_symlinks=False)` serves them cleanly.
                shutil.copy2(entry.path, dst_entry)
                copied_files += 1
            else:
                os.symlink(entry.path, dst_entry)
                linked_files += 1

for src in sys_site.iterdir():
    name = src.name
    if name in ("__pycache__", "pip") or name.startswith("pip-"):
        continue
    dst = target_site / name
    if name.endswith((".dist-info", ".egg-info")):
        if dst.exists() or dst.is_symlink():
            if dst.is_dir() and not dst.is_symlink():
                shutil.rmtree(dst, ignore_errors=True)
            else:
                dst.unlink(missing_ok=True)
        if src.is_dir():
            shutil.copytree(src, dst, symlinks=True)
        else:
            shutil.copy2(src, dst)
        copied_dist += 1
    elif src.is_dir():
        should_copy = name.lower().startswith(COPY_PKG_PREFIXES) or (name.lower() in STATIC_ASSET_DIRS)
        seed_dir_tree(src, dst, copy_files=should_copy)
    else:
        if not dst.exists() and not dst.is_symlink():
            os.symlink(str(src), str(dst))
            linked_files += 1

print(
    f"[venv] seeded isolated venv from {sys_site}: "
    f"copied_dist={copied_dist}, dirs={created_dirs}, file_links={linked_files}, copied_files={copied_files}"
)
PY
}

materialize_comfy_venv_web_assets() {
  local venv_dir="${1:-$VIRTUAL_ENV}"
  local sys_py
  sys_py="$(comfy_venv_system_python)"
  "$sys_py" - "$venv_dir" <<'PY'
import os
import shutil
import sys
from pathlib import Path

venv_dir = Path(sys.argv[1])
target_site = next((d for d in sorted(venv_dir.glob("lib/python*/site-packages")) if d.is_dir()), None)
if not target_site:
    raise SystemExit(0)

materialized = 0
for root_entry in sorted(target_site.glob("comfy*")):
    if root_entry.name.endswith((".dist-info", ".egg-info")):
        continue
    if root_entry.is_symlink():
        target = root_entry.resolve()
        if target.is_dir():
            root_entry.unlink()
            shutil.copytree(target, root_entry)
            materialized += 1
        elif target.is_file():
            root_entry.unlink()
            shutil.copy2(target, root_entry)
            materialized += 1
        continue
    if not root_entry.is_dir():
        continue
    for dirpath, dirnames, filenames in os.walk(root_entry, followlinks=False):
        dp = Path(dirpath)
        for dname in list(dirnames):
            dpath = dp / dname
            if dpath.is_symlink():
                target = dpath.resolve()
                if target.is_dir():
                    dpath.unlink()
                    shutil.copytree(target, dpath)
                    materialized += 1
                    dirnames.remove(dname)
        for fname in filenames:
            fpath = dp / fname
            if fpath.is_symlink():
                target = fpath.resolve()
                if target.is_file():
                    fpath.unlink()
                    shutil.copy2(target, fpath)
                    materialized += 1

if materialized:
    print(f"[venv] Materialized {materialized} symlinked comfy web/package asset(s) as real files.")
PY
}

ensure_comfy_venv_ready() {
  local venv_dir="${1:-$VIRTUAL_ENV}"
  local archive="${COMFY_VENV_ARCHIVE:-/workspace/.comfy_venv.tar.lz4}"
  local stamp_file="${COMFY_VENV_STAMP_FILE:-/workspace/.comfy_venv.stamp}"
  local expected_stamp archived_stamp=""

  expected_stamp="$(comfy_venv_base_stamp)"

  if is_comfy_venv_healthy "$venv_dir"; then
    materialize_comfy_venv_web_assets "$venv_dir"
    return 0
  fi

  if [[ -f "$archive" && -f "$stamp_file" ]]; then
    archived_stamp="$(cat "$stamp_file" 2>/dev/null || true)"
    if [[ "$archived_stamp" == "$expected_stamp" ]]; then
      echo "Creating venv at $venv_dir…"
      echo "[venv] Restoring persisted venv from $archive..."
      rm -rf "$venv_dir"
      mkdir -p "$venv_dir"
      if command -v lz4 >/dev/null 2>&1 && lz4 -dc "$archive" | tar -xf - -C "$venv_dir"; then
        if is_comfy_venv_healthy "$venv_dir"; then
          materialize_comfy_venv_web_assets "$venv_dir"
          comfy_venv_dist_fingerprint "$venv_dir" > "$COMFY_VENV_SAVED_FP_FILE" 2>/dev/null || true
          echo "[venv] Restored persisted venv successfully."
          return 0
        fi
        echo "[venv][warn] Restored venv failed CUDA/torch health check; rebuilding fresh..."
      else
        echo "[venv][warn] Failed to extract $archive; rebuilding fresh..."
      fi
    else
      echo "[venv] Base image changed (stamp mismatch); discarding stale $archive and seeding fresh venv..."
    fi
  fi

  seed_isolated_comfy_venv "$venv_dir"
}

activate_comfy_venv() {
  if [[ -f "$VIRTUAL_ENV/bin/activate" ]]; then
    # shellcheck disable=SC1091
    source "$VIRTUAL_ENV/bin/activate"
  else
    echo "Warning: $VIRTUAL_ENV/bin/activate not found; continuing without activation."
  fi
  echo "VIRTUAL_ENV: ${VIRTUAL_ENV:-}"
  echo "PATH: $PATH"
}

save_comfy_venv_archive() {
  local venv_dir="${1:-$VIRTUAL_ENV}"
  local archive="${COMFY_VENV_ARCHIVE:-/workspace/.comfy_venv.tar.lz4}"
  local stamp_file="${COMFY_VENV_STAMP_FILE:-/workspace/.comfy_venv.stamp}"

  [[ -x "$venv_dir/bin/python" ]] || return 0
  command -v lz4 >/dev/null 2>&1 || return 0
  mkdir -p "$(dirname "$archive")" 2>/dev/null || return 1

  local waited=0
  while ! mkdir "$COMFY_VENV_SAVE_LOCK_DIR" 2>/dev/null; do
    waited=$((waited + 1))
    if (( waited >= 120 )); then
      echo "[venv][warn] Timed out waiting for venv archive lock; skipping save"
      return 0
    fi
    sleep 0.5
  done

  (
    trap 'rmdir "$COMFY_VENV_SAVE_LOCK_DIR" 2>/dev/null || true' EXIT
    local cur_fp saved_fp="" cur_stamp saved_stamp=""
    cur_fp="$(comfy_venv_dist_fingerprint "$venv_dir" 2>/dev/null || echo "")"
    [[ -f "$COMFY_VENV_SAVED_FP_FILE" ]] && saved_fp="$(cat "$COMFY_VENV_SAVED_FP_FILE" 2>/dev/null || true)"
    cur_stamp="$(comfy_venv_base_stamp 2>/dev/null || echo "")"
    [[ -f "$stamp_file" ]] && saved_stamp="$(cat "$stamp_file" 2>/dev/null || true)"

    if [[ -n "$cur_fp" && "$cur_fp" == "$saved_fp" && -f "$archive" && "$cur_stamp" == "$saved_stamp" ]]; then
      exit 0
    fi

    local tmp_archive="${archive}.tmp.$$"
    local tmp_stamp="${stamp_file}.tmp.$$"
    echo "[venv] Persisting venv snapshot to $archive..."
    if tar -cf - -C "$venv_dir" . | lz4 -1 -q > "$tmp_archive"; then
      printf '%s\n' "$cur_stamp" > "$tmp_stamp"
      mv -f "$tmp_archive" "$archive"
      mv -f "$tmp_stamp" "$stamp_file"
      [[ -n "$cur_fp" ]] && printf '%s\n' "$cur_fp" > "$COMFY_VENV_SAVED_FP_FILE"
      echo "[venv] Persisted venv snapshot ($(du -sh "$archive" 2>/dev/null | awk '{print $1}'))"
    else
      rm -f "$tmp_archive" "$tmp_stamp"
      echo "[venv][warn] Failed to persist venv snapshot"
      exit 1
    fi
  )
}

prune_package_caches() {
  if command -v uv >/dev/null 2>&1; then
    uv cache prune --ci >/dev/null 2>&1 || true
  fi
  if [[ -n "${PIP_CACHE_DIR:-}" && -d "${PIP_CACHE_DIR}" ]]; then
    rm -rf "${PIP_CACHE_DIR:?}/http" "${PIP_CACHE_DIR:?}/wheels" 2>/dev/null || true
  fi
}

# --- Prepare isolated local venv (restore from /workspace archive or seed from system site-packages) ---
ensure_comfy_venv_ready "$VIRTUAL_ENV"
activate_comfy_venv

migrate_manager_settings
cleanup_legacy_manager

# Remove deprecated Comfyui_Minimax_h3_latent_Upscaler custom node (now native in ComfyUI)
for _obs_node in "/workspace/ComfyUI/custom_nodes/Comfyui_Minimax_h3_latent_Upscaler" "/Comfy/custom_nodes/Comfyui_Minimax_h3_latent_Upscaler"; do
  if [[ -d "$_obs_node" ]]; then
    rm -rf "$_obs_node"
    echo "[nodes] removed deprecated custom node $(basename "$_obs_node") (native in ComfyUI)"
  fi
done

if [[ "${NEW_MANAGER:-0}" == "1" ]]; then
  echo "STAGE: Ensuring ComfyUI Manager (pip)"
  if [[ "$USE_UV" == "1" ]]; then
    _mgr_link_mode="$(uv_link_mode_for_python "$VIRTUAL_ENV/bin/python")"
    _mgr_cargs=()
    if [[ -n "${PIP_CONSTRAINT:-}" ]]; then
      _mgr_cargs=(--constraint "$PIP_CONSTRAINT")
    fi
    if ! UV_LINK_MODE="$_mgr_link_mode" uv pip install --python "$VIRTUAL_ENV/bin/python" "${_mgr_cargs[@]}" --upgrade-package comfyui-manager comfyui-manager; then
      echo "[deps][warn] uv manager install failed; falling back to pip..."
      USE_UV=0 pip_install "$VIRTUAL_ENV/bin/python" --upgrade comfyui-manager
    fi
  else
    pip_install "$VIRTUAL_ENV/bin/python" --upgrade comfyui-manager
  fi
else
  echo "[manager] NEW_MANAGER!=1; skipping pip-installed Manager"
fi

# --- First boot: update baked /Comfy on local container disk before persisting to /workspace ---
FIRST_BOOT_REPO_UPDATES_DONE=0
if [[ ! -d /workspace/ComfyUI && -d /Comfy ]]; then
  image_comfy_head="$(current_image_comfy_head)"
  if [[ "${ENABLE_RUNTIME_REPO_UPDATES:-1}" == "1" ]]; then
    echo "STAGE: Updating ComfyUI and custom nodes"
    ( update_comfyui_core /Comfy ) || true
    update_custom_nodes_parallel /Comfy/custom_nodes || true
    prune_package_caches
    FIRST_BOOT_REPO_UPDATES_DONE=1
  fi
  echo "Persisting ComfyUI to /workspace (first boot)…"
  mv /Comfy /workspace/ComfyUI
  write_comfy_image_sync_marker /workspace/ComfyUI "${image_comfy_head:-}"
  refresh_comfy_image_sync_manifest /workspace/ComfyUI || true
else
  echo "ComfyUI already present in /workspace; skipping copy."
  if [[ "${SYNC_IMAGE_BAKED_COMFY_CORE:-0}" == "1" ]]; then
    sync_image_baked_comfy_core
  fi
  if [[ -d /Comfy/custom_nodes/ComfyUI-Web-Terminal && -d /workspace/ComfyUI/custom_nodes ]]; then
    mkdir -p /workspace/ComfyUI/custom_nodes/ComfyUI-Web-Terminal
    rsync -a --delete /Comfy/custom_nodes/ComfyUI-Web-Terminal/ /workspace/ComfyUI/custom_nodes/ComfyUI-Web-Terminal/
    echo "[nodes] synced ComfyUI-Web-Terminal to /workspace/ComfyUI/custom_nodes"
  fi
fi

if [[ -d /workspace/ComfyUI/models ]]; then
  if [[ ! -f /workspace/ComfyUI/models/vae_approx/taew2_1.safetensors && ! -f /workspace/ComfyUI/models/checkpoints/taew2_1.safetensors ]]; then
    mkdir -p /workspace/ComfyUI/models/vae_approx
    echo "Downloading TAE-W2.1 VAE approx model..."
    curl -fL --retry 3 \
      https://huggingface.co/Kijai/WanVideo_comfy/resolve/main/taew2_1.safetensors \
      -o /workspace/ComfyUI/models/vae_approx/taew2_1.safetensors || true
  fi
  if [[ ! -f /workspace/ComfyUI/models/vae_approx/taeh3.safetensors ]]; then
    mkdir -p /workspace/ComfyUI/models/vae_approx
    echo "Downloading TAE-H3 VAE approx model..."
    curl -fL --retry 3 \
      https://raw.githubusercontent.com/madebyollin/taehv/62f7591f59dfbb4c3c02b7a621d180a9eeaba26c/safetensors/taeh3.safetensors \
      -o /workspace/ComfyUI/models/vae_approx/taeh3.safetensors || true
  fi
fi

run_model_sync

ensure_manager_policy_files
cleanup_legacy_manager_settings_dir
patch_legacy_manager_blacklist_guard

ensure_nvidia_ngx_runtime() {
  local ngx_script="/scripts/ensure_nvidia_ngx.py"
  if [[ ! -f "$ngx_script" && -f "/workspace/scripts/ensure_nvidia_ngx.py" ]]; then
    ngx_script="/workspace/scripts/ensure_nvidia_ngx.py"
  fi
  if [[ -f "$ngx_script" ]]; then
    python3 "$ngx_script" || true
  fi
}

ensure_nvidia_ngx_runtime

# --- Verify pre-baked multi-arch SageAttention & clean up stale venv overrides ---
verify_sageattention_runtime() {
  local venv_dir="${1:-$VIRTUAL_ENV}"
  local py="$venv_dir/bin/python"
  [[ -x "$py" ]] || return 0

  "$py" - "$venv_dir" <<'PY' || true
import importlib.metadata as md
import os
import re
import shutil
import sys
from pathlib import Path

venv_dir = Path(sys.argv[1])
venv_site = next((d for d in sorted(venv_dir.glob("lib/python*/site-packages")) if d.is_dir()), None)
if not venv_site:
    raise SystemExit(0)

sys_site = None
for cand in (
    f"/usr/local/lib/python{sys.version_info.major}.{sys.version_info.minor}/dist-packages",
    "/usr/local/lib/python3.12/dist-packages",
    "/usr/lib/python3/dist-packages",
):
    if os.path.isdir(os.path.join(cand, "sageattention")):
        sys_site = Path(cand)
        break

def _find_dist(site_dir: Path):
    for dist in md.distributions(path=[str(site_dir)]):
        name = re.sub(r"[-_.]+", "-", dist.metadata.get("Name") or "").lower()
        if name == "sageattention":
            return dist
    return None

def _seed_dir_symlinks(src_dir: Path, dst_dir: Path) -> None:
    if dst_dir.is_symlink() or dst_dir.is_file():
        dst_dir.unlink(missing_ok=True)
    dst_dir.mkdir(parents=True, exist_ok=True)
    for entry in os.scandir(src_dir):
        if entry.name == "__pycache__":
            continue
        dst_entry = dst_dir / entry.name
        if entry.is_dir(follow_symlinks=True):
            _seed_dir_symlinks(Path(entry.path), dst_entry)
        elif not dst_entry.exists() and not dst_entry.is_symlink():
            os.symlink(entry.path, dst_entry)

sys_dist = _find_dist(sys_site) if sys_site else None
venv_dist = _find_dist(venv_site)
venv_pkg = venv_site / "sageattention"

# Detect stale local override (e.g. legacy sm86/sm89/sm120 wheel or PyPI 1.x)
needs_relink = False
if sys_site and sys_dist:
    if venv_dist is None or not venv_pkg.exists():
        needs_relink = True
    elif venv_dist.version != sys_dist.version:
        print(
            f"[sage][heal] Replacing stale venv sageattention {venv_dist.version} "
            f"with image multi-arch {sys_dist.version}"
        )
        needs_relink = True
    else:
        # Even if version string matches, ensure files link to sys_site rather than stale copies
        has_real_so = any(
            p.name.endswith(".so") and not p.is_symlink()
            for p in venv_pkg.rglob("*.so")
        )
        if has_real_so:
            print(f"[sage][heal] Replacing copied venv sageattention ({venv_dist.version}) with image symlinks")
            needs_relink = True

if needs_relink and sys_site and sys_dist:
    for item in list(venv_site.glob("sageattention*")):
        if item.is_symlink() or item.is_file():
            item.unlink(missing_ok=True)
        elif item.is_dir():
            shutil.rmtree(item, ignore_errors=True)
    for src_item in sys_site.glob("sageattention*"):
        dst_item = venv_site / src_item.name
        if src_item.name.endswith((".dist-info", ".egg-info")):
            if src_item.is_dir():
                shutil.copytree(src_item, dst_item, symlinks=True)
            else:
                shutil.copy2(src_item, dst_item)
        elif src_item.is_dir():
            _seed_dir_symlinks(src_item, dst_item)
        else:
            os.symlink(str(src_item), str(dst_item))
    venv_dist = _find_dist(venv_site)

active_ver = (venv_dist or sys_dist).version if (venv_dist or sys_dist) else "none"
try:
    import torch
    if torch.cuda.is_available():
        cap_major, cap_minor = torch.cuda.get_device_capability()
        cap = f"{cap_major}.{cap_minor}"
        supported = {"8.0", "8.6", "8.9", "9.0", "12.0"}
        if cap in supported:
            print(f"[sage] Active SageAttention {active_ver} (GPU SM {cap} supported)")
        else:
            print(f"[sage][warn] SageAttention {active_ver} present, but GPU SM {cap} has no native kernels (ComfyUI will fall back if needed)")
    else:
        print(f"[sage] Active SageAttention {active_ver} (CUDA unavailable during check)")
except Exception as exc:
    print(f"[sage][warn] SageAttention verification note: {exc}")
PY
}

verify_sageattention_runtime "$VIRTUAL_ENV"

# --- Optional first-boot restore (via ComfyUI_HuggingFace_Downloader's own backup.py API) ---
find_hf_downloader_nodepack() {
  local f
  f="$(find /workspace/ComfyUI/custom_nodes -maxdepth 2 -name backup.py -path '*[Hh]ugging[Ff]ace_[Dd]ownloader*' -print -quit 2>/dev/null || true)"
  [[ -n "$f" && -f "$(dirname "$f")/parse_link.py" ]] || return 1
  dirname "$f"
}

# hfd_restore base|models
#   base   -> nodepack restore_selected_from_huggingface() for everything except models/,
#             then applies the snapshot it stages via ComfyUI-Manager (merged with current nodes,
#             so nothing already installed gets disabled/downgraded).
#   models -> same nodepack function, one file at a time (skips files already complete),
#             clearing the HF cache after each file so disk usage never doubles.
hfd_restore() {
  (cd /workspace && COMFY_ROOT=/workspace/ComfyUI NEW_MANAGER="${NEW_MANAGER:-0}" "$VIRTUAL_ENV/bin/python" - "$1" <<'PY'
import importlib, os, shutil, subprocess, sys, types

mode = sys.argv[1]
comfy = os.environ["COMFY_ROOT"]
node_dir = os.environ["HFD_NODE_DIR"]
cache = os.path.join(comfy, "temp", "hfd_restore_cache")
if mode == "models":
    # must be set before huggingface_hub is imported
    os.environ["HF_HUB_CACHE"] = cache

# Load the nodepack as a package WITHOUT running its __init__ (which needs ComfyUI's server)
pkg = "hfd_nodepack"
m = types.ModuleType(pkg)
m.__path__ = [node_dir]
sys.modules[pkg] = m
backup = importlib.import_module(pkg + ".backup")

token, _ = backup.get_token_and_size_limit()
if not token:
    print("[restore][error] no HF token: set HF_TOKEN env or downloader.hf_token in comfy settings")
    sys.exit(2)

from huggingface_hub import HfApi
api = HfApi(token=token)
repo = backup._parse_repo_name(os.environ["COMFYUI_BACKUP"])
files = [f for f in api.list_repo_files(repo_id=repo, token=token) if f.startswith("ComfyUI/")]
MODELS = "ComfyUI/models/"
SNAP = backup.CUSTOM_NODES_SNAPSHOT_PATH


def apply_staged_snapshot():
    import yaml
    staged = os.path.join(comfy, "user", "__manager", "snapshots", os.path.basename(SNAP))
    if not os.path.isfile(staged):
        print("[restore] no staged custom nodes snapshot")
        return
    nodes_dir = os.path.join(comfy, "custom_nodes")
    if not os.path.isdir(nodes_dir):
        os.makedirs(nodes_dir, exist_ok=True)

    def norm(name):
        name = str(name).strip().rstrip("/").split("/")[-1].lower()
        if name.endswith(".git"):
            name = name[:-4]
        return name.replace("-", "").replace("_", "")

    installed_norm = {norm(d) for d in os.listdir(nodes_dir)}
    if os.environ.get("NEW_MANAGER") == "1":
        installed_norm.add("comfyuimanager")

    with open(staged, encoding="utf-8") as fh:
        snap = yaml.safe_load(fh) or {}

    to_install_git = []
    for u in (snap.get("git_custom_nodes") or {}).keys():
        if not u:
            continue
        if norm(u) not in installed_norm:
            to_install_git.append(u)
            installed_norm.add(norm(u))

    to_install_cnr = []
    for i in (snap.get("cnr_custom_nodes") or {}).keys():
        if not i:
            continue
        clean_id = str(i).split("@")[0].strip()
        if norm(clean_id) not in installed_norm:
            to_install_cnr.append(clean_id)
            installed_norm.add(norm(clean_id))

    total = len(to_install_git) + len(to_install_cnr)
    if total == 0:
        print("[restore] all custom nodes from backup already installed (keeping latest versions)")
        return
    print(f"[restore] installing {total} missing custom node(s) at latest versions (unpinned)...")

    env = dict(os.environ, PIP_NO_COMPILE="1")
    cm_cli = next((p for p in (os.path.join(nodes_dir, "ComfyUI-Manager", "cm-cli.py"),
                               os.path.join(nodes_dir, "comfyui-manager", "cm-cli.py")) if os.path.isfile(p)), None)
    use_comfy = shutil.which("comfy") is not None

    # 1. Install missing git custom nodes at latest default branch HEAD (no commit pinning)
    for url in to_install_git:
        print(f"[restore] installing git custom node (latest): {url}")
        installed_ok = False
        if cm_cli:
            rc = subprocess.run([sys.executable, cm_cli, "install", url], cwd=comfy, env=env, check=False).returncode
            if rc == 0:
                installed_ok = True
        if not installed_ok and use_comfy:
            rc = subprocess.run(["comfy", "--here", "--skip-prompt", "node", "install", url], cwd=comfy, env=env, check=False).returncode
            if rc == 0:
                installed_ok = True
        if not installed_ok:
            repo_name = url.rstrip("/").split("/")[-1]
            if repo_name.endswith(".git"):
                repo_name = repo_name[:-4]
            dest = os.path.join(nodes_dir, repo_name)
            if not os.path.exists(dest):
                rc = subprocess.run(["git", "clone", "--depth=1", url, dest], cwd=nodes_dir, check=False).returncode
                if rc == 0 and os.path.isfile(os.path.join(dest, "requirements.txt")):
                    subprocess.run([sys.executable, "-m", "pip", "install", "-r", os.path.join(dest, "requirements.txt")], check=False)

    # 2. Install missing CNR custom nodes at latest registry release (no version pinning)
    for node_name in to_install_cnr:
        print(f"[restore] installing CNR custom node (latest): {node_name}")
        if cm_cli:
            subprocess.run([sys.executable, cm_cli, "install", node_name], cwd=comfy, env=env, check=False)
        elif use_comfy:
            subprocess.run(["comfy", "--here", "--skip-prompt", "node", "install", node_name], cwd=comfy, env=env, check=False)
        else:
            print(f"[restore][warn] skipping CNR node {node_name}: neither cm-cli nor comfy-cli found")


if mode == "nodes":
    if SNAP in files:
        selections = [{"kind": "custom_nodes_all"}]
        print("[restore] staging custom nodes from backup...")
        print(backup.restore_selected_from_huggingface(repo, selections, target_dir=comfy))
    apply_staged_snapshot()
elif mode == "files":
    tops = sorted({"ComfyUI/" + f[len("ComfyUI/"):].split("/", 1)[0]
                   for f in files if not f.startswith(MODELS) and f != SNAP and not f.startswith("ComfyUI/custom_nodes/")})
    selections = [{"kind": "paths", "paths": tops}] if tops else []
    if selections:
        print(f"[restore] restoring non-model files ({len(tops)} directories: {', '.join(tops)})...")
        print(backup.restore_selected_from_huggingface(repo, selections, target_dir=comfy))
    else:
        print("[restore] no non-model files to restore")
elif mode == "base":
    tops = sorted({"ComfyUI/" + f[len("ComfyUI/"):].split("/", 1)[0]
                   for f in files if not f.startswith(MODELS) and f != SNAP})
    selections = [{"kind": "paths", "paths": tops}] if tops else []
    if SNAP in files:
        selections.append({"kind": "custom_nodes_all"})
    if selections:
        print(backup.restore_selected_from_huggingface(repo, selections, target_dir=comfy))
    apply_staged_snapshot()
else:
    sizes = {}
    try:
        for e in api.list_repo_tree(repo_id=repo, path_in_repo="ComfyUI/models", recursive=True, token=token):
            if getattr(e, "size", None) is not None:
                sizes[e.path] = e.size
    except Exception as exc:
        print(f"[restore][warn] could not read model sizes: {exc}")
    failed = 0
    model_files = sorted(f for f in files if f.startswith(MODELS))
    print(f"[restore] {len(model_files)} model file(s) in backup")
    for f in model_files:
        dst = os.path.join(comfy, f[len("ComfyUI/"):])
        if os.path.isfile(dst) and sizes.get(f) == os.path.getsize(dst):
            continue
        try:
            print(f"[restore] {f}")
            backup.restore_selected_from_huggingface(
                repo, [{"kind": "path", "path": f, "entry_type": "file"}], target_dir=comfy)
        except Exception as exc:
            failed += 1
            print(f"[restore][error] {f}: {exc}")
        finally:
            shutil.rmtree(cache, ignore_errors=True)
    print(f"[restore] models done, {failed} failed")
    sys.exit(1 if failed else 0)
PY
  )
}

echo "RESTORE_BACKUP: ${RESTORE_BACKUP:-}"
echo "COMFYUI_BACKUP: ${COMFYUI_BACKUP:-}"
RESTORE_JUST_RAN=0
if [[ "${RESTORE_BACKUP:-0}" == "1" && -n "${COMFYUI_BACKUP:-}" && -d "/workspace/ComfyUI" && ! -f "/workspace/.restore_nodes_done" && ! -f "/workspace/.restore_done" ]]; then
  echo "STAGE: Backup node restore"
  echo "[restore] first-boot restore enabled"
  echo "[INFO] First-boot custom nodes restore from ${COMFYUI_BACKUP}…"
  if ! "$VIRTUAL_ENV/bin/python" -c "import huggingface_hub, yaml, hf_transfer" 2>/dev/null; then
    pip_install "$VIRTUAL_ENV/bin/python" -q huggingface_hub PyYAML hf_transfer || true
  fi

  if HFD_NODE_DIR="$(find_hf_downloader_nodepack)"; then
    export HFD_NODE_DIR
    echo "[restore] using nodepack restore API from $HFD_NODE_DIR"
    echo "[restore] restoring custom nodes from backup (foreground)..."
    if hfd_restore nodes; then
      RESTORE_JUST_RAN=1
      touch /workspace/.restore_nodes_done
      # Clear any legacy restore-snapshot actions scheduled by ComfyUI-Manager
      rm -f /workspace/ComfyUI/user/*/ComfyUI-Manager/startup-scripts/restore-snapshot.* \
            /workspace/ComfyUI/user/__manager/startup-scripts/restore-snapshot.* 2>/dev/null || true
      echo "[restore] custom nodes restore complete"
      if [[ -f /workspace/ComfyUI/requirements.txt ]]; then
        echo "[restore] verifying ComfyUI core requirements after backup node restore..."
        install_comfyui_core_requirements "$VIRTUAL_ENV/bin/python" /workspace/ComfyUI/requirements.txt || true
      fi
    else
      echo "[restore][error] custom nodes restore failed; will retry on next boot"
    fi
    if [[ "${NEW_MANAGER:-0}" == "1" ]]; then
      cleanup_legacy_manager
    fi
  else
    echo "[restore][warn] ComfyUI_HuggingFace_Downloader nodepack (backup.py) not found; skipping restore"
  fi
else
  echo "Backup custom nodes restore skipped."
fi

# --- Apply baked/runtime defaults in comfy.settings.json (and re-apply after backup restore) ---
apply_runtime_comfy_settings() {
  local disable_timer=0
  if [[ "${DISABLE_SHUTDOWN_TIMER:-0}" == "1" || "${RUNPOD_DISABLE_SHUTDOWN_TIMER:-0}" == "1" || "${DISABLE_TIMER:-0}" == "1" || "${RUNPOD_TIMER_ENABLED:-1}" == "0" ]]; then
    disable_timer=1
    export DISABLE_SHUTDOWN_TIMER=1
    export RUNPOD_DISABLE_SHUTDOWN_TIMER=1
    export RUNPOD_TIMER_ENABLED=0
  fi

  local settings tmp
  for settings in \
      /workspace/ComfyUI/user/default/comfy.settings.json \
      /Comfy/user/default/comfy.settings.json; do
    [[ -f "$settings" ]] || continue
    tmp="${settings}.tmp"
    if jq \
        --arg repo "${COMFYUI_BACKUP-}" \
        --argjson disable_timer "$disable_timer" \
        '."Comfy.TutorialCompleted" = true
         | del(."Comfy.Workflow.Default", ."Comfy.Workspace.WorkflowOnLoad")
         | ."loramanager.usage_statistics" = false
         | ."Comfy.Execution.PreviewMethod" = "taesd"
         | ."VHS.LatentPreview" = false
         | (if $repo != "" then ."downloaderbackup.repo_name" = $repo else . end)
         | (if $disable_timer == 1 then ."runpod.enable_shutdown_timer" = false else . end)' \
        "$settings" > "$tmp" && mv "$tmp" "$settings"; then
      echo "[settings] applied runtime defaults in $settings"
    else
      rm -f "$tmp"
    fi
  done
}

# Files (input, output, user data) and models are restored in the background (parallel to startup, resumable)
if [[ "${RESTORE_BACKUP:-0}" == "1" && -n "${COMFYUI_BACKUP:-}" && -d "/workspace/ComfyUI" && ! -f "/workspace/.restore_done" ]]; then
  if HFD_NODE_DIR="$(find_hf_downloader_nodepack)"; then
    export HFD_NODE_DIR
    echo "[restore] restoring backup files and models in background (log: /restore.log)"
    (
      if [[ ! -f "/workspace/.restore_files_done" ]]; then
        echo "[restore] starting background files restore (input, output, user data)..."
        if hfd_restore files; then
          touch /workspace/.restore_files_done
          apply_runtime_comfy_settings
          echo "[restore] background files restore complete"
        else
          echo "[restore][warn] background files restore had failures"
        fi
      fi
      if [[ ! -f "/workspace/.restore_models_done" ]]; then
        echo "[restore] starting background models restore..."
        if hfd_restore models; then
          touch /workspace/.restore_models_done
          echo "[restore] background models restore complete"
          run_model_sync
        else
          echo "[restore][warn] background models restore had failures"
        fi
      fi
      if [[ -f "/workspace/.restore_files_done" && -f "/workspace/.restore_models_done" ]]; then
        touch /workspace/.restore_done
        echo "[restore] all backup data and models restored successfully"
      fi
    ) >> /restore.log 2>&1 &
  fi
fi

# --- Restore comfy_course workflows when NOT in student mode ---
# Supports both pre-persist (/Comfy) and post-persist (/workspace/ComfyUI) layouts.
if [[ "${STUDENT_MODE:-0}" != "1" ]]; then
  target_user_dir=""
  if [[ -d "/workspace/ComfyUI/user/default" ]]; then
    target_user_dir="/workspace/ComfyUI/user/default"
  elif [[ -d "/Comfy/user/default" ]]; then
    target_user_dir="/Comfy/user/default"
  fi

  if [[ -n "$target_user_dir" ]]; then
    rm -rf /tmp/comfy_course_tmp || true
    # Avoid exiting the whole script if network is flaky; sync into target safely without cross-device mv
    if git clone --depth=1 https://github.com/jnxmx/comfycourse_json.git /tmp/comfy_course_tmp 2>/dev/null; then
      rm -rf /tmp/comfy_course_tmp/.git || true
      mkdir -p "$target_user_dir/workflows/comfy_course"
      if command -v rsync >/dev/null 2>&1; then
        rsync -a --delete /tmp/comfy_course_tmp/ "$target_user_dir/workflows/comfy_course/" 2>/dev/null || \
          cp -a /tmp/comfy_course_tmp/. "$target_user_dir/workflows/comfy_course/" 2>/dev/null || true
      else
        cp -a /tmp/comfy_course_tmp/. "$target_user_dir/workflows/comfy_course/" 2>/dev/null || true
      fi
      rm -rf /tmp/comfy_course_tmp || true
      echo "[course] comfy_course restored to $target_user_dir/workflows/comfy_course"
    else
      echo "[course][warn] failed to clone comfycourse_json; skipping restore"
    fi
  else
    echo "[course] no Comfy user dir found; skipping comfy_course restore"
  fi
fi

# --- Apply baked/runtime defaults in comfy.settings.json ---
apply_runtime_comfy_settings


# --- Update core + custom nodes when repos change (idempotent) ---
if [[ -d /workspace/ComfyUI ]]; then
  if [[ "${ENABLE_RUNTIME_REPO_UPDATES:-1}" != "1" ]]; then
    echo "[updates] runtime git/custom-node updates disabled; keeping persisted workspace versions"
  elif [[ "${FIRST_BOOT_REPO_UPDATES_DONE:-0}" == "1" ]]; then
    echo "[updates] ComfyUI core and custom nodes already updated during first boot; skipping duplicate pass"
    if [[ "${RESTORE_JUST_RAN:-0}" == "1" ]]; then
      prune_package_caches
    fi
  else
    # Refresh preinstalled and runtime custom nodes on subsequent boots.
    echo "STAGE: Updating ComfyUI and custom nodes"
    update_comfyui_core /workspace/ComfyUI || true
    update_custom_nodes_parallel /workspace/ComfyUI/custom_nodes || true
    prune_package_caches
  fi
fi

# Persist any venv changes made during boot/updates asynchronously
save_comfy_venv_archive "$VIRTUAL_ENV" >/dev/null 2>&1 &

echo "pod started"

# --- SSH key (optional) ---
if [[ -n "${PUBLIC_KEY:-}" ]]; then
  mkdir -p ~/.ssh
  chmod 700 ~/.ssh
  echo "$PUBLIC_KEY" >> ~/.ssh/authorized_keys
  chmod 600 ~/.ssh/authorized_keys
  [[ -f /etc/ssh/ssh_host_ed25519_key ]] || ssh-keygen -A -q 2>/dev/null || true
  service ssh start
fi

# --- Main app supervision / switching ---
COMFY_APP_PID=""
FIZGIG_APP_PID=""

process_running() {
  is_pid_alive "${1:-}"
}

collect_descendants() {
  local root_pid="$1"
  local out=""
  local queue="$root_pid"
  while [[ -n "$queue" ]]; do
    local pid
    pid="$(echo "$queue" | awk '{print $1}')"
    queue="$(echo "$queue" | cut -d' ' -f2- )"
    local children
    children="$(ps -o pid= --ppid "$pid" 2>/dev/null | xargs)"
    if [[ -n "$children" ]]; then
      out="$out $children"
      queue="$queue $children"
    fi
  done
  echo "$out" | xargs
}

stop_process_group() {
  local pid_var_name="$1"
  local label="$2"
  local -n process_pid_ref="$pid_var_name"
  local pid="${process_pid_ref:-}"
  if ! process_running "$pid"; then
    process_pid_ref=""
    return 0
  fi
  echo "[switch] stopping $label (pid=$pid)"
  local pgid=""
  pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ' || true)"
  if [[ -n "$pgid" && "$pgid" != "$pid" ]]; then
    echo "[switch] killing group pgid=$pgid for $label"
    kill -TERM -- "-$pgid" 2>/dev/null || true
  fi
  kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  for _ in {1..20}; do
    if ! process_running "$pid"; then
      break
    fi
    sleep 0.5
  done
  if process_running "$pid"; then
    local desc
    desc="$(collect_descendants "$pid" 2>/dev/null || true)"
    if [[ -n "$desc" ]]; then
      echo "[switch] also killing descendants of $pid: $desc"
      kill -TERM $desc 2>/dev/null || true
      sleep 0.5
    fi
  fi
  if process_running "$pid"; then
    echo "[switch][warn] forcing $label to exit"
    if [[ -n "$pgid" ]]; then
      kill -KILL -- "-$pgid" 2>/dev/null || true
    fi
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    local descf
    descf="$(collect_descendants "$pid" 2>/dev/null || true)"
    if [[ -n "$descf" ]]; then
      kill -KILL $descf 2>/dev/null || true
    fi
    sleep 0.5
  fi
  wait "$pid" 2>/dev/null || true
  process_pid_ref=""
}

clear_gpu_runtime_state() {
  echo "[switch] clearing GPU memory caches"
  python3 - <<'PY'
import gc
try:
    import torch
except Exception as exc:
    print(f"[switch][warn] torch cleanup skipped: {exc}")
    raise SystemExit(0)

gc.collect()
try:
    if torch.cuda.is_available():
        torch.cuda.empty_cache()
        try:
            torch.cuda.ipc_collect()
        except Exception:
            pass
        print("[switch] torch CUDA cache cleared")
except Exception as exc:
    print(f"[switch][warn] CUDA cache cleanup failed: {exc}")
PY
  sleep 1
}

configure_cpu_thread_limits() {
  local host_cpus cg_cpus="" quota="" period="" effective_cpus max_threads
  host_cpus="$(nproc 2>/dev/null || echo 8)"
  if [[ ! "$host_cpus" =~ ^[0-9]+$ ]] || (( host_cpus < 1 )); then
    host_cpus=8
  fi

  if [[ -r /sys/fs/cgroup/cpu.max ]]; then
    read -r quota period < /sys/fs/cgroup/cpu.max || true
    if [[ "$quota" =~ ^[0-9]+$ && "$period" =~ ^[0-9]+$ ]] && (( quota > 0 && period > 0 )); then
      cg_cpus=$(( quota / period ))
      (( cg_cpus < 1 )) && cg_cpus=1
    fi
  elif [[ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us && -r /sys/fs/cgroup/cpu/cpu.cfs_period_us ]]; then
    read -r quota < /sys/fs/cgroup/cpu/cpu.cfs_quota_us || true
    read -r period < /sys/fs/cgroup/cpu/cpu.cfs_period_us || true
    if [[ "$quota" =~ ^[0-9]+$ && "$period" =~ ^[0-9]+$ ]] && (( quota > 0 && period > 0 )); then
      cg_cpus=$(( quota / period ))
      (( cg_cpus < 1 )) && cg_cpus=1
    fi
  fi

  if [[ -z "$cg_cpus" && "${RUNPOD_CPU_COUNT:-}" =~ ^[0-9]+$ ]] && (( RUNPOD_CPU_COUNT > 0 )); then
    cg_cpus="$RUNPOD_CPU_COUNT"
  fi

  effective_cpus="$host_cpus"
  if [[ -n "$cg_cpus" ]] && (( cg_cpus < effective_cpus )); then
    effective_cpus="$cg_cpus"
  fi

  max_threads="${MAX_OMP_THREADS:-16}"
  if [[ "$max_threads" =~ ^[0-9]+$ ]] && (( max_threads > 0 && effective_cpus > max_threads )); then
    effective_cpus="$max_threads"
  fi
  (( effective_cpus < 1 )) && effective_cpus=1

  export OMP_NUM_THREADS="${OMP_NUM_THREADS:-$effective_cpus}"
  export MKL_NUM_THREADS="${MKL_NUM_THREADS:-$OMP_NUM_THREADS}"
  export OPENBLAS_NUM_THREADS="${OPENBLAS_NUM_THREADS:-$OMP_NUM_THREADS}"
  export VECLIB_MAXIMUM_THREADS="${VECLIB_MAXIMUM_THREADS:-$OMP_NUM_THREADS}"
  export NUMEXPR_NUM_THREADS="${NUMEXPR_NUM_THREADS:-$OMP_NUM_THREADS}"
  export TORCH_NUM_THREADS="${TORCH_NUM_THREADS:-$OMP_NUM_THREADS}"
  export OMP_WAIT_POLICY="${OMP_WAIT_POLICY:-PASSIVE}"
  export KMP_BLOCKTIME="${KMP_BLOCKTIME:-0}"
  echo "[cpu] Thread pool configured: OMP_NUM_THREADS=${OMP_NUM_THREADS} OMP_WAIT_POLICY=${OMP_WAIT_POLICY} KMP_BLOCKTIME=${KMP_BLOCKTIME} (host_nproc=${host_cpus}, cgroup_cpus=${cg_cpus:-none})"
}

ensure_empty_default_workflow() {
  local py_bin=""
  if [[ -n "${VIRTUAL_ENV:-}" && -x "${VIRTUAL_ENV}/bin/python" ]]; then
    py_bin="${VIRTUAL_ENV}/bin/python"
  elif command -v python3 >/dev/null 2>&1; then
    py_bin="$(command -v python3)"
  else
    echo "[workflow][warn] python3 not found; skipping empty default workflow enforcement"
    return 0
  fi

  "$py_bin" - <<'PY' || echo "[workflow][warn] empty default workflow setup encountered an error"
import glob
import importlib.util
import json
import os
import re

BLANK_GRAPH = {
    "last_node_id": 0,
    "last_link_id": 0,
    "nodes": [],
    "links": [],
    "groups": [],
    "config": {},
    "extra": {},
    "version": 0.4,
}


def update_settings_file(path: str) -> None:
    parent = os.path.dirname(path)
    if not os.path.isdir(parent):
        return
    data = {}
    if os.path.isfile(path):
        with open(path, "r", encoding="utf-8") as fh:
            raw = fh.read().strip()
        if raw:
            loaded = json.loads(raw)
            if not isinstance(loaded, dict):
                raise ValueError(f"Expected JSON object in {path}")
            data = loaded
    changed = (
        data.get("Comfy.TutorialCompleted") is not True
        or "Comfy.Workflow.Default" in data
        or "Comfy.Workspace.WorkflowOnLoad" in data
    )
    data["Comfy.TutorialCompleted"] = True
    data.pop("Comfy.Workflow.Default", None)
    data.pop("Comfy.Workspace.WorkflowOnLoad", None)
    if changed or not os.path.isfile(path):
        tmp = f"{path}.tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(data, fh, indent=4)
            fh.write("\n")
        os.replace(tmp, path)
        print(f"[workflow] Enforced Comfy.TutorialCompleted=true in {path}")


def write_default_workflow_file(root: str) -> None:
    if not os.path.isdir(root):
        return
    path = os.path.join(root, "default_workflow.json")
    content = json.dumps(BLANK_GRAPH, separators=(",", ":")) + "\n"
    if os.path.isfile(path):
        with open(path, "r", encoding="utf-8") as fh:
            if fh.read() == content:
                return
    tmp = f"{path}.tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(content)
    os.replace(tmp, path)
    print(f"[workflow] Wrote empty default workflow to {path}")


def find_frontend_asset_dirs() -> list[str]:
    dirs: list[str] = []
    seen: set[str] = set()

    def add_dir(p: str) -> None:
        ap = os.path.abspath(p)
        if ap not in seen and os.path.isdir(ap):
            seen.add(ap)
            dirs.append(ap)

    try:
        spec = importlib.util.find_spec("comfyui_frontend_package")
    except Exception:
        spec = None
    if spec:
        locations = list(spec.submodule_search_locations or [])
        if not locations and spec.origin:
            locations = [os.path.dirname(spec.origin)]
        for loc in locations:
            add_dir(os.path.join(loc, "static", "assets"))

    for pattern in (
        "/opt/comfyui-venv/lib/python*/site-packages/comfyui_frontend_package/static/assets",
        "/workspace/ComfyUI/venv/lib/python*/site-packages/comfyui_frontend_package/static/assets",
        "/workspace/.venv/lib/python*/site-packages/comfyui_frontend_package/static/assets",
        "/usr/local/lib/python*/dist-packages/comfyui_frontend_package/static/assets",
        "/usr/local/lib/python*/site-packages/comfyui_frontend_package/static/assets",
    ):
        for match in glob.glob(pattern):
            add_dir(match)

    return dirs


def patch_frontend_assets(asset_dirs: list[str]) -> None:
    pat = re.compile(
        r"window\.comfyAPI\.defaultGraph\.defaultGraph\s*=\s*([A-Za-z0-9_$]+)[,;]\s*"
        r"window\.comfyAPI\.defaultGraph\.defaultGraphJSON\s*=\s*([A-Za-z0-9_$]+)[,;]\s*"
        r"window\.comfyAPI\.defaultGraph\.blankGraph\s*=\s*([A-Za-z0-9_$]+)"
    )

    for assets_dir in asset_dirs:
        candidates = sorted(glob.glob(os.path.join(assets_dir, "workflowStore-*.js")))
        other_js = sorted(
            p for p in glob.glob(os.path.join(assets_dir, "*.js"))
            if p not in candidates
        )
        patched_in_dir = False
        for js_path in candidates + other_js:
            try:
                with open(js_path, "r", encoding="utf-8") as fh:
                    text = fh.read()
            except Exception:
                continue
            if "window.comfyAPI.defaultGraph.defaultGraph" not in text:
                continue
            m = pat.search(text)
            if not m:
                continue
            dg_var, json_var, blank_var = m.group(1), m.group(2), m.group(3)
            prefix_window = text[max(0, m.start() - 160):m.start()]
            if f"Object.keys({dg_var}).forEach" in prefix_window:
                patched_in_dir = True
                break
            injection = (
                f"Object.keys({dg_var}).forEach(k=>delete {dg_var}[k]),"
                f"Object.assign({dg_var},{blank_var}),"
                f"{json_var}=JSON.stringify({blank_var}),"
            )
            new_text = text[:m.start()] + injection + text[m.start():]
            tmp = f"{js_path}.tmp"
            with open(tmp, "w", encoding="utf-8") as fh:
                fh.write(new_text)
            os.replace(tmp, js_path)
            print(f"[workflow] Patched defaultGraph to blankGraph in {js_path}")
            patched_in_dir = True
            break
        if not patched_in_dir:
            print(f"[workflow][warn] defaultGraph export pattern not found in {assets_dir}")


for settings_path in (
    "/workspace/ComfyUI/user/default/comfy.settings.json",
    "/Comfy/user/default/comfy.settings.json",
):
    try:
        update_settings_file(settings_path)
    except Exception as exc:
        print(f"[workflow][warn] Failed updating {settings_path}: {exc}")

for root_dir in ("/workspace/ComfyUI", "/Comfy"):
    try:
        write_default_workflow_file(root_dir)
    except Exception as exc:
        print(f"[workflow][warn] Failed writing default_workflow.json in {root_dir}: {exc}")

asset_dirs = find_frontend_asset_dirs()
if asset_dirs:
    patch_frontend_assets(asset_dirs)
else:
    print("[workflow][warn] comfyui_frontend_package static/assets directory not found")
PY
}

launch_comfyui_runtime() {
  local pin_cores=""
  cd /workspace/ComfyUI || return 1
  # Ensure ComfyUI allows all hosts and origins for proxy compatibility
  export COMFYUI_ALLOWED_HOSTS="*"
  export COMFYUI_CORS_ALLOWED_ORIGINS="*"
  configure_cpu_thread_limits
  if [[ "${CPU_CONFIRM_REQUIRED:-0}" == "1" && ! -f "${CPU_CONTINUE_FILE:-/tmp/continue_cpu}" ]]; then
    echo "STAGE: Waiting for CPU confirmation"
    echo "[cpu] Waiting for user confirmation on :${CPU_WAIT_PORT:-8188} before launching ComfyUI..."
    while [[ ! -f "${CPU_CONTINUE_FILE:-/tmp/continue_cpu}" ]]; do
      sleep 1
    done
    echo "[cpu] User confirmation received; continuing startup."
  fi
  if [[ -f "${CPU_CONTINUE_FILE:-/tmp/continue_cpu}" ]]; then
    pin_cores="${CPU_PIN_CANDIDATE:-}"
  fi
  if [[ -n "${COMFY_PLACEHOLDER_PID:-}" ]]; then
    kill "${COMFY_PLACEHOLDER_PID}" 2>/dev/null || true
    sleep 0.5
  fi
  ensure_empty_default_workflow
  echo "STAGE: Starting ComfyUI"
  local comfy_args=(--listen 0.0.0.0 --port 8188 --enable-cors-header "*" --enable-assets)
  if [[ "${NEW_MANAGER:-0}" == "1" ]]; then
    comfy_args+=(--enable-manager)
  fi
  if [[ "${ENABLE_AGENT:-1}" != "0" ]] && { [[ "${NIGHTLY_COMFYUI:-0}" == "1" ]] || "$VIRTUAL_ENV/bin/python" -c "import comfy_agent" >/dev/null 2>&1; }; then
    if [[ -z "${COMFY_BIN:-}" ]]; then
      for _cb in "${VIRTUAL_ENV}/bin/comfy-cli-slim" "${VIRTUAL_ENV}/bin/comfy" "/usr/local/bin/comfy-cli-slim" "/usr/local/bin/comfy"; do
        if [[ -x "$_cb" ]]; then
          export COMFY_BIN="$_cb"
          break
        fi
      done
      if [[ -z "${COMFY_BIN:-}" ]]; then
        _cb="$(command -v comfy-cli-slim || command -v comfy || true)"
        [[ -n "$_cb" ]] && export COMFY_BIN="$_cb"
      fi
    fi
    comfy_args+=(--enable-agent)
  fi
  if [[ "${DISABLE_PM:-0}" == "1" ]]; then
    comfy_args+=(--disable-pinned-memory)
  fi
  if [[ "${WORKSPACE_XFS:-0}" == "1" ]] || [[ "$(findmnt -n -o FSTYPE /workspace 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)" == "xfs" ]]; then
    echo "[volume] /workspace drive is xfs; adding --fast-disk startup flag"
    comfy_args+=(--fast-disk)
  fi
  if [[ "${DISABLE_CUDA_MALLOC:-0}" == "1" ]]; then
    echo "[gpu] DISABLE_CUDA_MALLOC=1 set; appending --disable-cuda-malloc"
    comfy_args+=(--disable-cuda-malloc)
  else
    local is_blackwell=0
    if nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | grep -qiE 'RTX 50[5-9]0|Blackwell|B100|B200|GB200|B300'; then
      is_blackwell=1
    else
      local ccap
      ccap="$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader 2>/dev/null | head -n1 | cut -d'.' -f1 || echo 0)"
      if [[ "${ccap:-0}" =~ ^[0-9]+$ ]] && (( ccap >= 10 )); then
        is_blackwell=1
      fi
    fi
    if (( is_blackwell == 1 )); then
      echo "[gpu] Blackwell family detected; using native cudaMallocAsync"
    fi
  fi
  if [[ -n "${RESERVE_VRAM:-}" ]]; then
    comfy_args+=(--reserve-vram "$RESERVE_VRAM")
  fi
  if [[ -n "${CACHE_RAM:-}" ]]; then
    local cache_ram_lc
    cache_ram_lc="$(printf '%s' "$CACHE_RAM" | tr '[:upper:]' '[:lower:]')"
    case "$cache_ram_lc" in
      0|off|false|none)
        echo "[ram] CACHE_RAM=${CACHE_RAM} set; using ComfyUI default --cache-ram"
        ;;
      *)
        local cache_ram_vals=()
        read -r -a cache_ram_vals <<< "$CACHE_RAM" || true
        if (( ${#cache_ram_vals[@]} > 0 )); then
          echo "[ram] CACHE_RAM=${CACHE_RAM} set; appending --cache-ram ${cache_ram_vals[*]}"
          comfy_args+=(--cache-ram "${cache_ram_vals[@]}")
        fi
        ;;
    esac
  fi
  local comfy_start_ts comfy_rc=0
  comfy_start_ts="$(date +%s)"
  if [[ -n "$pin_cores" ]] && command -v taskset >/dev/null 2>&1; then
    if taskset -c "$pin_cores" true >/dev/null 2>&1; then
      echo "[cpu] Applying CPU affinity mask: $pin_cores"
      PIP_NO_COMPILE=1 COMFYUI_ALLOWED_HOSTS="*" COMFYUI_CORS_ALLOWED_ORIGINS="*" taskset -c "$pin_cores" "$VIRTUAL_ENV/bin/python" main.py "${comfy_args[@]}"
      comfy_rc=$?
    else
      echo "[cpu][warn] Invalid CPU affinity mask '$pin_cores'; launching without taskset."
      PIP_NO_COMPILE=1 COMFYUI_ALLOWED_HOSTS="*" COMFYUI_CORS_ALLOWED_ORIGINS="*" "$VIRTUAL_ENV/bin/python" main.py "${comfy_args[@]}"
      comfy_rc=$?
    fi
  else
    PIP_NO_COMPILE=1 COMFYUI_ALLOWED_HOSTS="*" COMFYUI_CORS_ALLOWED_ORIGINS="*" "$VIRTUAL_ENV/bin/python" main.py "${comfy_args[@]}"
    comfy_rc=$?
  fi

  local comfy_elapsed=$(( $(date +%s) - comfy_start_ts ))
  if (( comfy_rc != 0 && comfy_elapsed < 30 )) && [[ ! -f /tmp/.comfy_core_repaired_once ]] && [[ -f /workspace/ComfyUI/requirements.txt ]]; then
    if tail -n 60 /server.log /workspace/ComfyUI/user/comfyui.log 2>/dev/null | grep -qE "ImportError:|ModuleNotFoundError:"; then
      touch /tmp/.comfy_core_repaired_once
      echo "[comfyui][heal] ComfyUI exited early (rc=$comfy_rc, ${comfy_elapsed}s) with ImportError/ModuleNotFoundError; repairing core requirements once..."
      install_comfyui_core_requirements "$VIRTUAL_ENV/bin/python" /workspace/ComfyUI/requirements.txt || true
    fi
  fi
  return "$comfy_rc"
}

launch_fizgig_runtime() {
  if ! prepare_fizgig_runtime; then
    echo "[fizgig][error] prepare_fizgig_runtime failed; cannot start UI" >> /fizgig_setup.log
    return 1
  fi
  if [[ -n "${FIZGIG_PLACEHOLDER_PID:-}" ]]; then
    kill "${FIZGIG_PLACEHOLDER_PID}" 2>/dev/null || true
    sleep 0.5
    kill -9 "${FIZGIG_PLACEHOLDER_PID}" 2>/dev/null || true
  fi
  pkill -f "fizgig_wait_page.py.*${FIZGIG_UI_PORT}" 2>/dev/null || true
  pkill -f "app_switch_page.py.*${FIZGIG_UI_PORT}" 2>/dev/null || true
  sleep 0.5
  echo "[fizgig] starting web UI on :$FIZGIG_UI_PORT (PATH prefixed with venv)" >> /fizgig_setup.log
  cd "$FIZGIG_DIR" || return 1
  local hf_env=()
  if ! "$FIZGIG_VENV/bin/python" -c "import hf_transfer" 2>/dev/null; then
    hf_env=(-u HF_HUB_ENABLE_HF_TRANSFER)
  fi
  env -u VNC_PASSWORD -u FIZGIG_PASSWORD "${hf_env[@]}" \
    PATH="$FIZGIG_VENV/bin:$PATH" \
    VIRTUAL_ENV="$FIZGIG_VENV" \
    PYTHON="$FIZGIG_VENV/bin/python" \
    "$FIZGIG_VENV/bin/python" fizgig.py --web --port "$FIZGIG_UI_PORT" --host 127.0.0.1 >> /fizgig_ui.log 2>&1
}

export -f is_pid_alive
export -f is_fizgig_venv_healthy
export -f placeholder_running
export -f stop_placeholder_process
export -f uv_link_mode_for_python
export -f pip_install
export -f pip_install_requirements
export -f install_comfyui_core_requirements
export -f prepare_fizgig_runtime
export -f configure_cpu_thread_limits
export -f ensure_empty_default_workflow
export -f launch_comfyui_runtime
export -f launch_fizgig_runtime
export -f comfy_venv_system_python
export -f comfy_venv_base_stamp
export -f comfy_venv_dist_fingerprint
export -f save_comfy_venv_archive
export -f prune_package_caches
export COMFY_VENV_ARCHIVE
export COMFY_VENV_STAMP_FILE
export COMFY_VENV_SAVE_LOCK_DIR
export COMFY_VENV_SAVED_FP_FILE
export CPU_CONFIRM_REQUIRED
export CPU_CONTINUE_FILE
export CPU_WAIT_PORT
export CPU_PIN_CANDIDATE
export VIRTUAL_ENV
export NEW_MANAGER
export DISABLE_PM
export WORKSPACE_XFS
export DISABLE_CUDA_MALLOC
export RESERVE_VRAM
export CACHE_RAM
export FIZGIG_DIR
export FIZGIG_REPO_URL
export FIZGIG_REPO_REF
export FIZGIG_VENV
export FIZGIG_UI_PORT
export FIZGIG_UPDATE
export APP_STATE_DIR
export NIGHTLY_COMFYUI
export DISABLE_SHUTDOWN_TIMER
export RUNPOD_DISABLE_SHUTDOWN_TIMER
export RUNPOD_TIMER_ENABLED
export PIP_CONSTRAINT
export PIP_BUILD_CONSTRAINT
export UV_CONSTRAINT
export UV_BUILD_CONSTRAINT
export PIP_EXTRA_INDEX_URL
export UV_EXTRA_INDEX_URL
export UV_INDEX_STRATEGY
export LD_LIBRARY_PATH

spawn_app_session() {
  local command_text="$1"
  if command -v setsid >/dev/null 2>&1; then
    setsid bash -lc "$command_text" &
  else
    bash -lc "$command_text" &
  fi
}

## detect_child_pid removed: rely on supervisor shell PID as group leader

start_comfy_app_process() {
  save_comfy_venv_archive "$VIRTUAL_ENV" >/dev/null 2>&1 &
  stop_placeholder_process COMFY_PLACEHOLDER_PID
  start_comfy_startup_placeholder || true
  ensure_nginx_started || true
  export COMFY_PLACEHOLDER_PID
  spawn_app_session 'launch_comfyui_runtime'
  COMFY_APP_PID=$!
  echo "[comfyui] supervisor child started (pid=$COMFY_APP_PID)"
  # brief check: if the process exits immediately, sleep to avoid fast respawn loops
  sleep 2
  if ! process_running "${COMFY_APP_PID:-}"; then
    echo "[comfyui][warn] comfy process exited immediately; backing off before restart" >> /placeholder.log 2>&1 || true
    sleep 5
  fi
}

start_fizgig_app_process() {
  stop_placeholder_process FIZGIG_PLACEHOLDER_PID
  start_fizgig_startup_placeholder || true
  ensure_nginx_started || true
  export FIZGIG_PLACEHOLDER_PID
  spawn_app_session 'launch_fizgig_runtime'
  FIZGIG_APP_PID=$!
  echo "[fizgig] supervisor child started (pid=$FIZGIG_APP_PID)"
  # brief check: if the process exits immediately, sleep to avoid fast respawn loops
  sleep 2
  if ! process_running "${FIZGIG_APP_PID:-}"; then
    echo "[fizgig][warn] fizgig process exited immediately; backing off before restart" >> /fizgig_setup.log 2>&1 || true
    if [[ -f /fizgig_ui.log ]]; then
      echo "[fizgig][error] last /fizgig_ui.log lines:" >> /fizgig_setup.log
      tail -n 25 /fizgig_ui.log >> /fizgig_setup.log 2>&1 || true
    fi
    sleep 5
  fi
}

active_app_placeholder_running() {
  local app_name="$1"
  case "$app_name" in
    comfyui)
      placeholder_running "${COMFY_PLACEHOLDER_PID:-}"
      ;;
    fizgig)
      placeholder_running "${FIZGIG_PLACEHOLDER_PID:-}"
      ;;
    *)
      return 1
      ;;
  esac
}

ensure_selected_app_running() {
  local selected_app
  selected_app="$(normalize_app_name "$1")"
  case "$selected_app" in
    comfyui)
      start_fizgig_switch_placeholder || true
      if process_running "${COMFY_APP_PID:-}"; then
        if active_app_placeholder_running "$selected_app"; then
          set_app_runtime_state "comfyui" "comfyui" "starting-comfyui" "Starting ComfyUI"
        else
          set_app_runtime_state "comfyui" "comfyui" "running" "ComfyUI is the main app on :8188"
        fi
        return 0
      fi
      set_app_runtime_state "comfyui" "comfyui" "starting-comfyui" "Starting ComfyUI"
      start_comfy_app_process
      ;;
    fizgig)
      start_comfy_switch_placeholder || true
      if process_running "${FIZGIG_APP_PID:-}"; then
        if active_app_placeholder_running "$selected_app"; then
          set_app_runtime_state "fizgig" "fizgig" "starting-fizgig" "Starting Fizgig"
        else
          set_app_runtime_state "fizgig" "fizgig" "running" "Fizgig is the main app on :8081"
        fi
        return 0
      fi
      set_app_runtime_state "fizgig" "fizgig" "starting-fizgig" "Starting Fizgig"
      start_fizgig_app_process
      ;;
  esac
}

switch_to_app() {
  local target_app
  target_app="$(normalize_app_name "$1")"
  local current_app
  current_app="$(normalize_app_name "${2:-}")"

  if [[ "$current_app" == "$target_app" ]]; then
    ensure_selected_app_running "$target_app"
    return 0
  fi

  case "$current_app" in
    comfyui)
      set_app_runtime_state "comfyui" "$target_app" "stopping-comfyui" "Stopping ComfyUI before starting Fizgig"
      stop_process_group COMFY_APP_PID "ComfyUI"
      save_comfy_venv_archive "$VIRTUAL_ENV" || true
      set_app_runtime_state "comfyui" "$target_app" "clearing-vram" "Clearing GPU memory after ComfyUI shutdown"
      clear_gpu_runtime_state
      start_comfy_switch_placeholder || true
      ;;
    fizgig)
      set_app_runtime_state "fizgig" "$target_app" "stopping-fizgig" "Stopping Fizgig before starting ComfyUI"
      stop_process_group FIZGIG_APP_PID "Fizgig"
      set_app_runtime_state "fizgig" "$target_app" "clearing-vram" "Clearing GPU memory after Fizgig shutdown"
      clear_gpu_runtime_state
      start_fizgig_switch_placeholder || true
      ;;
  esac

  case "$target_app" in
    comfyui)
      set_app_runtime_state "comfyui" "comfyui" "starting-comfyui" "Starting ComfyUI"
      run_model_sync
      start_comfy_app_process
      ;;
    fizgig)
      set_app_runtime_state "fizgig" "fizgig" "starting-fizgig" "Starting Fizgig"
      run_model_sync
      start_fizgig_app_process
      ;;
  esac
}

CURRENT_MAIN_APP="comfyui"
set_app_runtime_state "$CURRENT_MAIN_APP" "$CURRENT_MAIN_APP" "booting-comfyui" "ComfyUI is selected as the main app"
start_fizgig_switch_placeholder || true
switch_to_app "$CURRENT_MAIN_APP" ""

# If ComfyUI is the active app, prepare Fizgig runtime in the background
# so it is ready for instantaneous launch when switched.
if [[ "$CURRENT_MAIN_APP" != "fizgig" ]]; then
  echo "[fizgig] Triggering background preparation of Fizgig runtime..."
  prepare_fizgig_runtime &
fi

handle_supervisor_shutdown() {
  echo "[shutdown] Signal received; flushing persisted venv snapshot before exit..."
  save_comfy_venv_archive "$VIRTUAL_ENV" || true
  stop_process_group COMFY_APP_PID "ComfyUI" || true
  stop_process_group FIZGIG_APP_PID "Fizgig" || true
  exit 0
}
trap handle_supervisor_shutdown TERM INT

while true; do
  desired_app="$(normalize_app_name "$(read_state_value "$APP_DESIRED_FILE" "$CURRENT_MAIN_APP")")"
  if [[ "$desired_app" != "$CURRENT_MAIN_APP" ]]; then
    switch_to_app "$desired_app" "$CURRENT_MAIN_APP"
    CURRENT_MAIN_APP="$desired_app"
  else
    ensure_selected_app_running "$CURRENT_MAIN_APP"
  fi
  ensure_nginx_started || true
  sleep 2
done
