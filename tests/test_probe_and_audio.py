"""Tests for scripts/probe_devices.py and scripts/desktop_audio.py safety fixes."""

from __future__ import annotations

import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import desktop_audio  # noqa: E402


class TestProbeDevices(unittest.TestCase):
    def test_probe_runs_via_python_and_ps51(self) -> None:
        venv_py = ROOT / ".venv" / "Scripts" / "python.exe"
        probe_script = SCRIPTS / "probe_devices.py"

        # 1. Direct Python invocation
        r_py = subprocess.run(
            [str(venv_py), str(probe_script)],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=60,
        )
        self.assertEqual(r_py.returncode, 0, f"stderr={r_py.stderr}")
        data = json.loads(r_py.stdout)
        self.assertTrue(data["ok"])
        self.assertIn("ffmpeg_path", data)
        self.assertIn("displays", data)
        self.assertGreaterEqual(len(data["displays"]), 1)
        self.assertIn("gpu_pipeline", data)
        self.assertIn("virtual_desktop", data)
        print(
            f"[probe] encoders={data['encoders']} gpu_pipeline={data['gpu_pipeline']} "
            f"scale_ok={data['gpu_scale_ok']} detail={data.get('gpu_verify_detail')!r} "
            f"reason={data.get('gpu_pipeline_reason')!r}"
        )

        # 2. Windows PowerShell 5.1 invocation (verifies zero quoting regressions)
        ps_cmd = f"& '{venv_py}' '{probe_script}' --skip-gpu-check"
        r_ps = subprocess.run(
            ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps_cmd],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=30,
        )
        self.assertEqual(r_ps.returncode, 0, f"ps stderr={r_ps.stderr}")
        ps_data = json.loads(r_ps.stdout)
        self.assertTrue(ps_data["ok"])
        self.assertEqual(ps_data["display_width"], data["display_width"])


class TestDesktopAudioSafety(unittest.TestCase):
    def test_pinned_non_loopback_device_raises(self) -> None:
        class FakePyAudio:
            def get_device_info_by_index(self, idx: int) -> dict:
                return {"index": idx, "name": "USB Microphone", "isLoopbackDevice": False}

            def get_loopback_device_info_generator(self):
                return iter([{"index": 9, "name": "Speakers (Realtek) [Loopback]", "isLoopbackDevice": True}])

        with self.assertRaises(RuntimeError):
            desktop_audio._resolve_loopback_device(FakePyAudio(), mock.MagicMock(), device_index=2)

    def test_default_ambiguous_loopbacks_raise(self) -> None:
        class FakePyAudio:
            def get_default_wasapi_loopback(self):
                raise RuntimeError("no default")

            def get_host_api_info_by_type(self, api_type):
                return {"defaultOutputDevice": 1}

            def get_device_info_by_index(self, idx: int) -> dict:
                return {"index": idx, "name": "Missing Output"}

            def get_loopback_device_info_generator(self):
                return iter([
                    {"index": 10, "name": "Device A [Loopback]", "isLoopbackDevice": True},
                    {"index": 11, "name": "Device B [Loopback]", "isLoopbackDevice": True},
                ])

        with self.assertRaises(RuntimeError):
            desktop_audio._resolve_loopback_device(FakePyAudio(), mock.MagicMock(), device_index=None)

    def test_dry_run_without_loopback_returns_nonzero(self) -> None:
        class FakeMod:
            paWASAPI = 13
            paInt16 = 8
            paContinue = 0
            paComplete = 1

            class PyAudio:
                def get_default_wasapi_loopback(self):
                    raise RuntimeError("none")

                def get_host_api_info_by_type(self, _):
                    raise RuntimeError("none")

                def get_loopback_device_info_generator(self):
                    return iter([])

                def terminate(self):
                    pass

        with mock.patch.object(desktop_audio, "_import_pyaudio", return_value=FakeMod()):
            rc = desktop_audio.run_bridge(
                output_url="",
                device_index=None,
                target_rate=48000,
                target_channels=2,
                bitrate="128k",
                ffmpeg_override=None,
                dry_run_seconds=0.2,
            )
        self.assertEqual(rc, 3)


if __name__ == "__main__":
    unittest.main()
