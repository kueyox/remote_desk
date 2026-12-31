"""Standalone device, display topology, encoder, and GPU pipeline probe.

Outputs strictly ASCII JSON to stdout; diagnostic notes go to stderr.
Designed to avoid PowerShell 5.1 inline `python -c` quoting bugs.
"""

from __future__ import annotations

import argparse
import ctypes
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from ctypes import wintypes
from pathlib import Path
from typing import Any

ROOT_DIR = Path(__file__).resolve().parent.parent
LOCAL_FFMPEG = ROOT_DIR / "bin" / "ffmpeg" / "ffmpeg.exe"
_CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0


def _enable_per_monitor_dpi() -> None:
    if os.name != "nt":
        return
    try:
        # DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4
        ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
        return
    except Exception:
        pass
    try:
        # PROCESS_PER_MONITOR_DPI_AWARE = 2
        ctypes.windll.shcore.SetProcessDpiAwareness(2)
        return
    except Exception:
        pass
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass


def _resolve_ffmpeg(explicit: str | None) -> tuple[str | None, str | None]:
    """Return (ffmpeg_cmd_for_yaml, ffmpeg_exec_path)."""
    if explicit:
        p = Path(explicit)
        if p.is_file():
            try:
                rel = p.resolve().relative_to(ROOT_DIR.resolve())
                return rel.as_posix(), str(p.resolve())
            except ValueError:
                return str(p.resolve()), str(p.resolve())
        found = shutil.which(explicit)
        if found:
            return found, found
        return None, None

    if LOCAL_FFMPEG.is_file():
        return "bin/ffmpeg/ffmpeg.exe", str(LOCAL_FFMPEG)

    found = shutil.which("ffmpeg")
    if found:
        return found, found
    return None, None


def _run(cmd: list[str], timeout: float = 15.0) -> subprocess.CompletedProcess[str]:
    env = {**os.environ, "PYTHONUTF8": "1", "PYTHONIOENCODING": "utf-8"}
    return subprocess.run(
        cmd,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
        env=env,
        creationflags=_CREATE_NO_WINDOW,
    )


def _run_bytes(cmd: list[str], timeout: float = 15.0) -> subprocess.CompletedProcess[bytes]:
    env = {**os.environ, "PYTHONUTF8": "1", "PYTHONIOENCODING": "utf-8"}
    return subprocess.run(
        cmd,
        capture_output=True,
        timeout=timeout,
        env=env,
        creationflags=_CREATE_NO_WINDOW,
    )


def _get_ffmpeg_version(ffmpeg_exec: str) -> str:
    try:
        r = _run([ffmpeg_exec, "-version"], timeout=10.0)
        if r.returncode == 0 and r.stdout:
            return r.stdout.splitlines()[0].strip()
    except Exception:
        pass
    return ""


def _enumerate_displays() -> tuple[list[dict[str, Any]], dict[str, int]]:
    _enable_per_monitor_dpi()
    if os.name != "nt":
        return (
            [
                {
                    "index": 0,
                    "device_name": "DISPLAY1",
                    "is_primary": True,
                    "left": 0,
                    "top": 0,
                    "width": 1920,
                    "height": 1080,
                    "hz": 60,
                    "orientation": 0,
                }
            ],
            {"left": 0, "top": 0, "width": 1920, "height": 1080},
        )

    class RECT(ctypes.Structure):
        _fields_ = [
            ("left", wintypes.LONG),
            ("top", wintypes.LONG),
            ("right", wintypes.LONG),
            ("bottom", wintypes.LONG),
        ]

    class MONITORINFOEXW(ctypes.Structure):
        _fields_ = [
            ("cbSize", wintypes.DWORD),
            ("rcMonitor", RECT),
            ("rcWork", RECT),
            ("dwFlags", wintypes.DWORD),
            ("szDevice", wintypes.WCHAR * 32),
        ]

    class DEVMODEW(ctypes.Structure):
        _fields_ = [
            ("dmDeviceName", wintypes.WCHAR * 32),
            ("dmSpecVersion", wintypes.WORD),
            ("dmDriverVersion", wintypes.WORD),
            ("dmSize", wintypes.WORD),
            ("dmDriverExtra", wintypes.WORD),
            ("dmFields", wintypes.DWORD),
            ("dmPositionX", wintypes.LONG),
            ("dmPositionY", wintypes.LONG),
            ("dmDisplayOrientation", wintypes.DWORD),
            ("dmDisplayFixedOutput", wintypes.DWORD),
            ("dmColor", ctypes.c_short),
            ("dmDuplex", ctypes.c_short),
            ("dmYResolution", ctypes.c_short),
            ("dmTTOption", ctypes.c_short),
            ("dmCollate", ctypes.c_short),
            ("dmFormName", wintypes.WCHAR * 32),
            ("dmLogPixels", wintypes.WORD),
            ("dmBitsPerPel", wintypes.DWORD),
            ("dmPelsWidth", wintypes.DWORD),
            ("dmPelsHeight", wintypes.DWORD),
            ("dmDisplayFlags", wintypes.DWORD),
            ("dmDisplayFrequency", wintypes.DWORD),
        ]

    user32 = ctypes.windll.user32
    raw_displays: list[dict[str, Any]] = []

    MONITORENUMPROC = ctypes.WINFUNCTYPE(
        wintypes.BOOL,
        wintypes.HANDLE,
        wintypes.HDC,
        ctypes.POINTER(RECT),
        wintypes.LPARAM,
    )

    def _cb(hmon: int, hdc: int, lprect: Any, lparam: int) -> bool:
        mi = MONITORINFOEXW()
        mi.cbSize = ctypes.sizeof(MONITORINFOEXW)
        if not user32.GetMonitorInfoW(hmon, ctypes.byref(mi)):
            return True
        left = int(mi.rcMonitor.left)
        top = int(mi.rcMonitor.top)
        width = int(mi.rcMonitor.right - mi.rcMonitor.left)
        height = int(mi.rcMonitor.bottom - mi.rcMonitor.top)
        hz = 60
        orientation = 0
        dm = DEVMODEW()
        dm.dmSize = ctypes.sizeof(DEVMODEW)
        if user32.EnumDisplaySettingsW(mi.szDevice, -1, ctypes.byref(dm)):
            width = int(dm.dmPelsWidth) or width
            height = int(dm.dmPelsHeight) or height
            hz = int(dm.dmDisplayFrequency) or hz
            orientation = int(dm.dmDisplayOrientation)
            left = int(dm.dmPositionX)
            top = int(dm.dmPositionY)
        raw_displays.append(
            {
                "device_name": str(mi.szDevice),
                "is_primary": bool(mi.dwFlags & 0x1),
                "left": left,
                "top": top,
                "width": width,
                "height": height,
                "hz": hz,
                "orientation": orientation,
            }
        )
        return True

    cb = MONITORENUMPROC(_cb)
    user32.EnumDisplayMonitors(None, None, cb, 0)

    if not raw_displays:
        raw_displays.append(
            {
                "device_name": "DISPLAY1",
                "is_primary": True,
                "left": 0,
                "top": 0,
                "width": 1920,
                "height": 1080,
                "hz": 60,
                "orientation": 0,
            }
        )

    # Primary monitor first, then deterministic spatial ordering.
    raw_displays.sort(key=lambda d: (0 if d["is_primary"] else 1, d["left"], d["top"], d["device_name"]))
    displays: list[dict[str, Any]] = []
    for idx, d in enumerate(raw_displays):
        displays.append({"index": idx, **d})

    min_x = min(d["left"] for d in displays)
    min_y = min(d["top"] for d in displays)
    max_x = max(d["left"] + d["width"] for d in displays)
    max_y = max(d["top"] + d["height"] for d in displays)
    virtual_desktop = {
        "left": int(min_x),
        "top": int(min_y),
        "width": int(max_x - min_x),
        "height": int(max_y - min_y),
    }
    return displays, virtual_desktop


def _verify_encoded_h264(
    ffmpeg_exec: str,
    h264_path: Path,
    expected_w: int,
    expected_h: int,
) -> tuple[bool, str]:
    """Decode 1 frame from synthetic black|white H.264 and check pix_fmt + luma range."""
    # Check stream pix_fmt and dimensions from ffmpeg stderr
    dec = _run_bytes(
        [
            ffmpeg_exec,
            "-hide_banner",
            "-i",
            str(h264_path),
            "-frames:v",
            "1",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-",
        ],
        timeout=15.0,
    )
    stderr_text = dec.stderr.decode("utf-8", errors="replace")
    if dec.returncode != 0:
        return False, f"decode failed (rc={dec.returncode}): {stderr_text.strip()[:240]}"

    pix_match = re.search(r"Stream #0:\d+.*Video: h264.*?,\s*(yuvj?420p|nv12|yuv444p|rgb0|bgr0|gbrp)", stderr_text)
    pix_fmt = pix_match.group(1) if pix_match else "unknown"
    if pix_fmt not in ("yuv420p", "yuvj420p", "nv12"):
        return False, f"unexpected decoded pix_fmt={pix_fmt}"

    expected_bytes = expected_w * expected_h * 3
    if len(dec.stdout) < expected_bytes:
        return False, f"short decoded frame ({len(dec.stdout)} < {expected_bytes})"

    buf = dec.stdout[:expected_bytes]
    mid_y = expected_h // 2
    left_x = expected_w // 4
    right_x = (expected_w * 3) // 4

    def _luma_at(x: int, y: int) -> int:
        off = (y * expected_w + x) * 3
        r, g, b = buf[off], buf[off + 1], buf[off + 2]
        return int(round((r + g + b) / 3.0))

    black_val = _luma_at(left_x, mid_y)
    white_val = _luma_at(right_x, mid_y)
    if black_val > 12 or white_val < 240:
        return False, f"color range drift (black={black_val}, white={white_val}, pix_fmt={pix_fmt})"
    return True, f"ok (pix_fmt={pix_fmt}, black={black_val}, white={white_val})"


def _probe_gpu_pipeline(ffmpeg_exec: str, encoder: str) -> dict[str, Any]:
    result: dict[str, Any] = {
        "gpu_pipeline": "cpu_readback",
        "gpu_scale_ok": False,
        "gpu_pipeline_reason": "",
        "gpu_verify_detail": "",
    }
    if encoder not in ("h264_amf", "h264_nvenc"):
        result["gpu_pipeline_reason"] = f"no zero-copy probe for {encoder}"
        return result

    def _test_cmd(vf: str, enc_args: list[str], out_w: int, out_h: int, in_w: int = 640, in_h: int = 360) -> tuple[bool, str]:
        half = in_w // 2
        src_filter = (
            f"color=c=black:s={half}x{in_h}:r=30:d=0.25[b];"
            f"color=c=white:s={half}x{in_h}:r=30:d=0.25[w];"
            f"[b][w]hstack,format=bgra,{vf}[out]"
        )
        with tempfile.TemporaryDirectory() as tmpdir:
            out_file = Path(tmpdir) / "probe.h264"
            cmd = [
                ffmpeg_exec,
                "-hide_banner",
                "-loglevel",
                "error",
                "-init_hw_device",
                "d3d11va=d3d11:",
                "-filter_hw_device",
                "d3d11",
                "-filter_complex",
                src_filter,
                "-map",
                "[out]",
                *enc_args,
                "-b:v",
                "4000k",
                "-maxrate",
                "5000k",
                "-bufsize",
                "6000k",
                "-an",
                "-f",
                "h264",
                str(out_file),
            ]
            enc_proc = _run(cmd, timeout=20.0)
            if enc_proc.returncode != 0 or not out_file.is_file() or out_file.stat().st_size == 0:
                err = (enc_proc.stderr or "").strip().splitlines()
                tail = " | ".join(err[-3:]) if err else f"rc={enc_proc.returncode}"
                return False, f"encode failed: {tail}"
            return _verify_encoded_h264(ffmpeg_exec, out_file, out_w, out_h)

    if encoder == "h264_amf":
        amf_args = [
            "-fps_mode", "cfr",
            "-c:v", "h264_amf",
            "-usage", "ultralowlatency",
            "-profile:v", "constrained_baseline",
            "-rc", "cbr",
            "-bf", "0",
            "-g", "30",
            "-header_spacing", "30",
            "-forced_idr", "1",
        ]
        vf_main = "hwupload,vpp_amf=format=nv12:color_profile=bt709:in_color_range=full:out_color_range=studio,setpts=PTS-STARTPTS"
        ok, detail = _test_cmd(vf_main, amf_args, 640, 360)
        if not ok:
            result["gpu_pipeline_reason"] = f"amf_vpp failed: {detail}"
            return result
        vf_scale = "hwupload,vpp_amf=w=1280:h=720:scale_type=bicubic:format=nv12:color_profile=bt709:in_color_range=full:out_color_range=studio,setpts=PTS-STARTPTS"
        scale_ok, scale_detail = _test_cmd(vf_scale, amf_args, 1280, 720, in_w=1920, in_h=1080)
        result["gpu_pipeline"] = "amf_vpp"
        result["gpu_scale_ok"] = scale_ok
        result["gpu_verify_detail"] = detail
        if not scale_ok:
            result["gpu_pipeline_reason"] = f"amf_vpp scale failed: {scale_detail}"
        return result

    if encoder == "h264_nvenc":
        nv_args = [
            "-fps_mode", "cfr",
            "-c:v", "h264_nvenc",
            "-preset", "p3",
            "-tune", "ull",
            "-zerolatency", "1",
            "-rc", "cbr",
            "-bf", "0",
            "-g", "30",
            "-forced-idr", "1",
        ]
        reasons: list[str] = []

        # Candidate 1: D3D11 -> CUDA interop + scale_cuda
        vf_cuda = "hwupload,hwmap=derive_device=cuda,scale_cuda=format=nv12,setpts=PTS-STARTPTS"
        ok_cuda, detail_cuda = _test_cmd(vf_cuda, nv_args, 640, 360)
        if ok_cuda:
            vf_cuda_scale = "hwupload,hwmap=derive_device=cuda,scale_cuda=w=1280:h=720:format=nv12,setpts=PTS-STARTPTS"
            scale_ok, scale_detail = _test_cmd(vf_cuda_scale, nv_args, 1280, 720, in_w=1920, in_h=1080)
            result["gpu_pipeline"] = "nvenc_cuda"
            result["gpu_scale_ok"] = scale_ok
            result["gpu_verify_detail"] = detail_cuda
            if not scale_ok:
                result["gpu_pipeline_reason"] = f"nvenc_cuda scale failed: {scale_detail}"
            return result
        reasons.append(f"nvenc_cuda: {detail_cuda}")

        # Candidate 2: Direct D3D11 hardware frame into h264_nvenc
        vf_d3d11 = "hwupload,setpts=PTS-STARTPTS"
        ok_d3d11, detail_d3d11 = _test_cmd(vf_d3d11, nv_args, 640, 360)
        if ok_d3d11:
            result["gpu_pipeline"] = "nvenc_d3d11"
            result["gpu_scale_ok"] = False
            result["gpu_verify_detail"] = detail_d3d11
            return result
        reasons.append(f"nvenc_d3d11: {detail_d3d11}")

        result["gpu_pipeline_reason"] = "; ".join(reasons)
        return result

    return result


def probe(ffmpeg_override: str | None = None, skip_gpu_check: bool = False) -> tuple[dict[str, Any], int]:
    errors: dict[str, str] = {}
    ffmpeg_yaml, ffmpeg_exec = _resolve_ffmpeg(ffmpeg_override)
    if not ffmpeg_exec or not ffmpeg_yaml:
        payload = {
            "ok": False,
            "errors": {"ffmpeg": "ffmpeg executable not found (checked bin/ffmpeg/ffmpeg.exe and PATH)"},
        }
        return payload, 2

    ffmpeg_version = _get_ffmpeg_version(ffmpeg_exec)

    # Displays
    displays: list[dict[str, Any]] = []
    virtual_desktop = {"left": 0, "top": 0, "width": 1920, "height": 1080}
    try:
        displays, virtual_desktop = _enumerate_displays()
    except Exception as exc:
        errors["displays"] = str(exc)
        displays = [
            {
                "index": 0,
                "device_name": "DISPLAY1",
                "is_primary": True,
                "left": 0,
                "top": 0,
                "width": 1920,
                "height": 1080,
                "hz": 60,
                "orientation": 0,
            }
        ]

    primary = displays[0]

    # Encoders quick screen
    encoders: list[str] = []
    try:
        listed = _run([ffmpeg_exec, "-hide_banner", "-encoders"], timeout=10.0).stdout
        for enc in ("h264_nvenc", "h264_qsv", "h264_amf", "libx264"):
            if f" {enc} " in listed:
                t = _run(
                    [
                        ffmpeg_exec,
                        "-hide_banner",
                        "-loglevel",
                        "error",
                        "-f",
                        "lavfi",
                        "-i",
                        "color=c=black:s=256x256:r=25:d=0.1",
                        "-c:v",
                        enc,
                        "-pix_fmt",
                        "yuv420p",
                        "-f",
                        "null",
                        "-",
                    ],
                    timeout=15.0,
                )
                if t.returncode == 0:
                    encoders.append(enc)
    except Exception as exc:
        errors["encoders"] = str(exc)

    gpu_info: dict[str, Any] = {
        "gpu_pipeline": "cpu_readback",
        "gpu_scale_ok": False,
        "gpu_pipeline_reason": "skipped",
        "gpu_verify_detail": "",
    }
    if not skip_gpu_check and encoders:
        try:
            gpu_info = _probe_gpu_pipeline(ffmpeg_exec, encoders[0])
        except Exception as exc:
            errors["gpu_pipeline"] = str(exc)
            gpu_info["gpu_pipeline_reason"] = str(exc)

    # DirectShow video/audio
    dshow: dict[str, list[str]] = {"video": [], "audio": []}
    try:
        out = _run([ffmpeg_exec, "-hide_banner", "-list_devices", "true", "-f", "dshow", "-i", "dummy"], timeout=10.0)
        for line in (out.stderr + "\n" + out.stdout).splitlines():
            m = re.search(r'"([^"]+)"\s+\((video|audio)\)', line)
            if m:
                dshow[m.group(2)].append(m.group(1))
    except Exception as exc:
        errors["dshow"] = str(exc)

    # WASAPI loopback devices via desktop_audio.py
    loopback_devices: list[dict[str, Any]] = []
    try:
        scripts_dir = str(ROOT_DIR / "scripts")
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        import desktop_audio  # type: ignore

        lb = desktop_audio.list_loopback_devices()
        loopback_devices = lb.get("devices", []) if isinstance(lb, dict) else []
        if isinstance(lb, dict) and lb.get("error"):
            errors["loopback"] = str(lb["error"])
    except Exception as exc:
        errors["loopback"] = str(exc)

    payload = {
        "ok": True,
        "ffmpeg_path": ffmpeg_yaml,
        "ffmpeg_exec": ffmpeg_exec,
        "ffmpeg_version": ffmpeg_version,
        "encoders": encoders,
        **gpu_info,
        "video": dshow["video"],
        "audio": dshow["audio"],
        "loopback": loopback_devices,
        "displays": displays,
        "virtual_desktop": virtual_desktop,
        "display_width": int(primary["width"]),
        "display_height": int(primary["height"]),
        "display_hz": int(primary["hz"]),
        "active_displays": len(displays),
        "errors": errors,
    }
    return payload, 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Probe local displays, FFmpeg encoders, GPU pipeline, and AV devices")
    parser.add_argument("--ffmpeg", default=None, help="Explicit ffmpeg executable path")
    parser.add_argument("--skip-gpu-check", action="store_true", help="Skip GPU zero-copy pipeline verification")
    args = parser.parse_args()

    payload, rc = probe(ffmpeg_override=args.ffmpeg, skip_gpu_check=args.skip_gpu_check)
    print(json.dumps(payload, ensure_ascii=True))
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
