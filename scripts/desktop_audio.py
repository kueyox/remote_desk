"""WASAPI loopback system audio capture helper for go2rtc exec source.

Usage in go2rtc.yaml:
  exec:.venv/Scripts/python.exe scripts/desktop_audio.py {output}

Improvements:
- Opens the WASAPI loopback device first and feeds its native sample rate and
  channel count directly to FFmpeg (-af aresample=48000:async=1), eliminating
  per-sample Python resampling in normal operation.
- Periodically checks whether the Windows default output device changed when
  --device-index is not pinned, seamlessly reopening onto the new speaker.
"""

from __future__ import annotations

import argparse
import array
import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

ROOT_DIR = Path(__file__).resolve().parent.parent
DEFAULT_FFMPEG = ROOT_DIR / "bin" / "ffmpeg" / "ffmpeg.exe"
_CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0) if os.name == "nt" else 0


def _import_pyaudio() -> Any:
    try:
        import pyaudiowpatch as pyaudio  # type: ignore
    except ImportError:
        return None
    return pyaudio


def list_loopback_devices() -> dict[str, Any]:
    pyaudio = _import_pyaudio()
    if pyaudio is None:
        return {
            "pyaudiowpatch_installed": False,
            "default_device_index": None,
            "devices": [],
            "error": "pyaudiowpatch is not installed",
        }

    p = pyaudio.PyAudio()
    try:
        default_idx: int | None = None
        default_speaker_name: str = ""
        try:
            wasapi_info = p.get_host_api_info_by_type(pyaudio.paWASAPI)
            default_out = p.get_device_info_by_index(wasapi_info["defaultOutputDevice"])
            default_speaker_name = str(default_out.get("name", ""))
        except Exception:
            pass

        devices: list[dict[str, Any]] = []
        for idx in range(p.get_device_count()):
            info = p.get_device_info_by_index(idx)
            if not info.get("isLoopbackDevice", False):
                continue
            name = str(info.get("name", ""))
            is_default = bool(default_speaker_name and default_speaker_name in name)
            if is_default and default_idx is None:
                default_idx = idx
            devices.append(
                {
                    "index": idx,
                    "name": name,
                    "channels": int(info.get("maxInputChannels", 2)),
                    "sample_rate": int(info.get("defaultSampleRate", 48000)),
                    "is_default": is_default,
                }
            )

        if default_idx is None and devices:
            default_idx = devices[0]["index"]
            devices[0]["is_default"] = True

        return {
            "pyaudiowpatch_installed": True,
            "default_device_index": default_idx,
            "devices": devices,
        }
    finally:
        p.terminate()


def _get_default_output_name(pyaudio: Any) -> str:
    """Query the current Windows default WASAPI output speaker name."""
    p = pyaudio.PyAudio()
    try:
        wasapi_info = p.get_host_api_info_by_type(pyaudio.paWASAPI)
        default_out = p.get_device_info_by_index(wasapi_info["defaultOutputDevice"])
        return str(default_out.get("name", ""))
    except Exception:
        return ""
    finally:
        p.terminate()


def _resolve_loopback_device(p: Any, pyaudio: Any, device_index: int | None) -> dict[str, Any]:
    if device_index is not None:
        info = p.get_device_info_by_index(device_index)
        if info.get("isLoopbackDevice", False):
            return info
        target_name = str(info.get("name", ""))
        for loopback in p.get_loopback_device_info_generator():
            if target_name and target_name in str(loopback.get("name", "")):
                return loopback
        raise RuntimeError(
            f"Device index {device_index} ({target_name!r}) is not a WASAPI loopback device "
            "and no matching loopback device was found"
        )

    try:
        dev = p.get_default_wasapi_loopback()
        if dev and dev.get("isLoopbackDevice", False):
            return dev
    except Exception:
        pass

    target_name = ""
    try:
        wasapi_info = p.get_host_api_info_by_type(pyaudio.paWASAPI)
        default_out = p.get_device_info_by_index(wasapi_info["defaultOutputDevice"])
        target_name = str(default_out.get("name", ""))
    except Exception:
        pass

    loopbacks = list(p.get_loopback_device_info_generator())
    if target_name:
        for loopback in loopbacks:
            if target_name in str(loopback.get("name", "")):
                return loopback

    if len(loopbacks) == 1:
        return loopbacks[0]

    if not loopbacks:
        raise RuntimeError("No WASAPI loopback device found")
    raise RuntimeError(
        f"Cannot uniquely determine default WASAPI loopback device (default output={target_name!r}, "
        f"found {len(loopbacks)} loopback devices); specify --device-index explicitly"
    )


def _fallback_convert_pcm(
    raw: bytes,
    src_rate: int,
    src_channels: int,
    dst_rate: int,
    dst_channels: int,
) -> bytes:
    """Fallback converter used only if a hot-switched speaker differs from FFmpeg's stdin format."""
    if not raw or src_channels <= 0 or dst_channels <= 0:
        return b""
    if src_rate == dst_rate and src_channels == dst_channels:
        return raw

    samples = array.array("h")
    samples.frombytes(raw)
    if sys.byteorder != "little":
        samples.byteswap()

    frame_count = len(samples) // src_channels
    if frame_count <= 0:
        return b""

    if src_channels == dst_channels:
        ch_samples = samples[: frame_count * src_channels]
    elif dst_channels == 2:
        ch_samples = array.array("h", [0]) * (frame_count * 2)
        if src_channels == 1:
            for i in range(frame_count):
                s = samples[i]
                ch_samples[i * 2] = s
                ch_samples[i * 2 + 1] = s
        else:
            for i in range(frame_count):
                base = i * src_channels
                ch_samples[i * 2] = samples[base]
                ch_samples[i * 2 + 1] = samples[base + 1]
    else:
        ch_samples = array.array("h", [0]) * (frame_count * dst_channels)
        for i in range(frame_count):
            base = i * src_channels
            s = samples[base]
            out_base = i * dst_channels
            for c in range(dst_channels):
                ch_samples[out_base + c] = s

    if src_rate == dst_rate:
        out = ch_samples
    else:
        out_frames = max(1, int(round(frame_count * dst_rate / src_rate)))
        out = array.array("h", [0]) * (out_frames * dst_channels)
        ratio = (frame_count - 1) / max(1, out_frames - 1) if out_frames > 1 else 0.0
        max_idx = frame_count - 1
        for i in range(out_frames):
            pos = i * ratio
            idx0 = int(pos)
            if idx0 >= max_idx:
                idx0 = max_idx
                idx1 = max_idx
                frac = 0.0
            else:
                idx1 = idx0 + 1
                frac = pos - idx0
            base0 = idx0 * dst_channels
            base1 = idx1 * dst_channels
            out_base = i * dst_channels
            inv = 1.0 - frac
            for c in range(dst_channels):
                val = int(ch_samples[base0 + c] * inv + ch_samples[base1 + c] * frac)
                if val > 32767:
                    val = 32767
                elif val < -32768:
                    val = -32768
                out[out_base + c] = val

    if sys.byteorder != "little":
        out.byteswap()
    return out.tobytes()


def _resolve_ffmpeg(explicit: str | None) -> str:
    if explicit:
        return explicit
    if DEFAULT_FFMPEG.is_file():
        return str(DEFAULT_FFMPEG)
    return "ffmpeg"


def run_bridge(
    output_url: str,
    device_index: int | None,
    target_rate: int,
    target_channels: int,
    bitrate: str,
    ffmpeg_override: str | None,
    dry_run_seconds: float | None,
) -> int:
    pyaudio = _import_pyaudio()
    if pyaudio is None:
        sys.stderr.write("ERROR: pyaudiowpatch is not installed\n")
        sys.stderr.flush()
        return 2

    stop_event = threading.Event()

    def _on_signal(signum: int, frame: Any) -> None:
        stop_event.set()

    for sig_name in ("SIGINT", "SIGTERM"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                signal.signal(sig, _on_signal)
            except ValueError:
                pass

    # Probe native format from the initial loopback device so FFmpeg handles resampling in C.
    in_rate = target_rate
    in_channels = target_channels
    init_speaker_name = ""
    try:
        probe_p = pyaudio.PyAudio()
        try:
            init_dev = _resolve_loopback_device(probe_p, pyaudio, device_index)
            in_rate = max(8000, int(round(float(init_dev.get("defaultSampleRate", target_rate)))))
            in_channels = max(1, int(init_dev.get("maxInputChannels", target_channels)))
            init_speaker_name = str(init_dev.get("name", ""))
        finally:
            probe_p.terminate()
    except Exception as exc:
        sys.stderr.write(f"WARN: initial loopback probe failed ({exc}); using {target_rate}Hz/{target_channels}ch\n")
        sys.stderr.flush()

    ffmpeg_exe = _resolve_ffmpeg(ffmpeg_override)
    cmd = [
        ffmpeg_exe,
        "-hide_banner",
        "-loglevel",
        "warning",
        "-f",
        "s16le",
        "-ar",
        str(in_rate),
        "-ac",
        str(in_channels),
        "-i",
        "pipe:0",
        "-af",
        f"aresample={target_rate}:async=1,asetpts=PTS-STARTPTS",
        "-c:a",
        "libopus",
        "-application",
        "lowdelay",
        "-b:a",
        bitrate,
        "-ar",
        str(target_rate),
        "-ac",
        str(target_channels),
        "-vn",
    ]
    if dry_run_seconds is not None:
        cmd.extend(["-t", str(dry_run_seconds), "-f", "null", "-"])
    else:
        cmd.extend(["-f", "rtsp", "-rtsp_transport", "tcp", output_url])

    ff_proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.DEVNULL,
        stderr=sys.stderr,
        creationflags=_CREATE_NO_WINDOW,
    )
    assert ff_proc.stdin is not None

    tick_seconds = 0.020
    frames_per_tick = max(1, int(round(in_rate * tick_seconds)))
    chunk_bytes = frames_per_tick * in_channels * 2
    max_buffer_bytes = chunk_bytes * 10
    silence_chunk = b"\x00" * chunk_bytes

    buf = bytearray()
    buf_lock = threading.Lock()
    stats_lock = threading.Lock()
    opened_ok = False
    callback_frames = 0
    silence_ticks = 0
    reopen_count = 0
    dropped_bytes = 0

    def _clear_buffer() -> None:
        with buf_lock:
            buf.clear()

    def _open_stream(p: Any) -> tuple[Any, dict[str, Any]]:
        nonlocal callback_frames, dropped_bytes
        dev = _resolve_loopback_device(p, pyaudio, device_index)
        src_rate = max(8000, int(round(float(dev.get("defaultSampleRate", in_rate)))))
        src_channels = max(1, int(dev.get("maxInputChannels", in_channels)))
        need_convert = (src_rate != in_rate) or (src_channels != in_channels)

        def _callback(in_data: bytes, frame_count: int, time_info: Any, status_flags: int) -> tuple[None, int]:
            nonlocal callback_frames, dropped_bytes
            if stop_event.is_set():
                return (None, pyaudio.paComplete)
            if in_data:
                with stats_lock:
                    callback_frames += int(frame_count)
                payload = (
                    _fallback_convert_pcm(in_data, src_rate, src_channels, in_rate, in_channels)
                    if need_convert
                    else in_data
                )
                if payload:
                    with buf_lock:
                        buf.extend(payload)
                        if len(buf) > max_buffer_bytes:
                            excess = len(buf) - max_buffer_bytes
                            align = in_channels * 2
                            excess -= excess % align
                            if excess > 0:
                                del buf[:excess]
                                with stats_lock:
                                    dropped_bytes += excess
            return (None, pyaudio.paContinue)

        stream = p.open(
            format=pyaudio.paInt16,
            channels=src_channels,
            rate=src_rate,
            input=True,
            input_device_index=int(dev["index"]),
            frames_per_buffer=max(256, int(round(src_rate * 0.02))),
            stream_callback=_callback,
        )
        stream.start_stream()
        return stream, dev

    p = None
    stream = None
    current_default_name = _get_default_output_name(pyaudio) if device_index is None else ""
    next_tick = time.monotonic()
    last_reopen = 0.0
    last_default_check = time.monotonic()
    deadline = (time.monotonic() + dry_run_seconds + 0.5) if dry_run_seconds is not None else None

    if init_speaker_name:
        sys.stderr.write(f"INFO: FFmpeg native input {in_rate}Hz/{in_channels}ch -> Opus {target_rate}Hz/{target_channels}ch\n")
        sys.stderr.flush()

    try:
        while not stop_event.is_set():
            if ff_proc.poll() is not None:
                break
            if deadline is not None and time.monotonic() >= deadline:
                break

            now = time.monotonic()
            # Hot-switch when Windows default playback device changes (only when not pinned).
            if device_index is None and now - last_default_check >= 5.0:
                last_default_check = now
                new_default_name = _get_default_output_name(pyaudio)
                if new_default_name and current_default_name and new_default_name != current_default_name:
                    sys.stderr.write(
                        f"INFO: default output changed ({current_default_name} -> {new_default_name}); reopening loopback\n"
                    )
                    sys.stderr.flush()
                    current_default_name = new_default_name
                    if stream is not None:
                        try:
                            stream.stop_stream()
                            stream.close()
                        except Exception:
                            pass
                        stream = None
                    _clear_buffer()
                    last_reopen = 0.0
                elif new_default_name and not current_default_name:
                    current_default_name = new_default_name

            if stream is None or not stream.is_active():
                if now - last_reopen >= 1.5:
                    last_reopen = now
                    reopen_count += 1
                    try:
                        if stream is not None:
                            try:
                                stream.close()
                            except Exception:
                                pass
                            stream = None
                        if p is not None:
                            try:
                                p.terminate()
                            except Exception:
                                pass
                        _clear_buffer()
                        p = pyaudio.PyAudio()
                        stream, dev = _open_stream(p)
                        opened_ok = True
                        sys.stderr.write(
                            f"INFO: WASAPI loopback opened [{dev['index']}] {dev.get('name', '')}\n"
                        )
                        sys.stderr.flush()
                    except Exception as exc:
                        sys.stderr.write(f"WARN: WASAPI loopback open failed: {exc}\n")
                        sys.stderr.flush()
                        stream = None

            with buf_lock:
                if len(buf) >= chunk_bytes:
                    out_chunk = bytes(buf[:chunk_bytes])
                    del buf[:chunk_bytes]
                elif len(buf) > 0:
                    out_chunk = bytes(buf) + b"\x00" * (chunk_bytes - len(buf))
                    buf.clear()
                else:
                    out_chunk = silence_chunk
                    with stats_lock:
                        silence_ticks += 1

            try:
                ff_proc.stdin.write(out_chunk)
                ff_proc.stdin.flush()
            except (BrokenPipeError, OSError):
                break

            next_tick += tick_seconds
            sleep_for = next_tick - time.monotonic()
            if sleep_for > 0:
                time.sleep(sleep_for)
            elif sleep_for < -0.1:
                next_tick = time.monotonic()
    except KeyboardInterrupt:
        pass
    finally:
        stop_event.set()
        if stream is not None:
            try:
                stream.stop_stream()
                stream.close()
            except Exception:
                pass
        if p is not None:
            try:
                p.terminate()
            except Exception:
                pass
        try:
            ff_proc.stdin.close()
        except Exception:
            pass
        try:
            rc = ff_proc.wait(timeout=3.0)
        except Exception:
            ff_proc.terminate()
            try:
                rc = ff_proc.wait(timeout=2.0)
            except Exception:
                ff_proc.kill()
                rc = -1

    if dry_run_seconds is not None:
        with stats_lock:
            summary = {
                "opened_ok": opened_ok,
                "callback_frames": callback_frames,
                "silence_ticks": silence_ticks,
                "reopen_count": reopen_count,
                "dropped_bytes": dropped_bytes,
                "ffmpeg_rc": rc,
            }
        sys.stderr.write(f"STATS: {json.dumps(summary, ensure_ascii=True)}\n")
        sys.stderr.flush()
        if not opened_ok:
            return 3

    return 0 if rc in (0, None) else rc


def main() -> int:
    parser = argparse.ArgumentParser(description="WASAPI loopback -> FFmpeg Opus RTSP helper for go2rtc")
    parser.add_argument("output", nargs="?", default="", help="go2rtc RTSP output URL ({output})")
    parser.add_argument("--list", action="store_true", help="List WASAPI loopback devices as ASCII JSON")
    parser.add_argument("--device-index", type=int, default=None, help="PyAudio device index")
    parser.add_argument("--rate", type=int, default=48000, help="Output Opus sample rate")
    parser.add_argument("--channels", type=int, default=2, help="Output Opus channel count")
    parser.add_argument("--bitrate", default="128k", help="Opus bitrate (e.g. 128k)")
    parser.add_argument("--ffmpeg", default=None, help="Path to ffmpeg executable")
    parser.add_argument("--dry-run-seconds", type=float, default=None, help="Test encoding to null muxer")
    args = parser.parse_args()

    if args.list:
        print(json.dumps(list_loopback_devices(), ensure_ascii=True))
        return 0

    if args.dry_run_seconds is None and not args.output:
        parser.error("output RTSP URL is required unless --list or --dry-run-seconds is set")

    return run_bridge(
        output_url=args.output,
        device_index=args.device_index,
        target_rate=args.rate,
        target_channels=args.channels,
        bitrate=args.bitrate,
        ffmpeg_override=args.ffmpeg,
        dry_run_seconds=args.dry_run_seconds,
    )


if __name__ == "__main__":
    raise SystemExit(main())
