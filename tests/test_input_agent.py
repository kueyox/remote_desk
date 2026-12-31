"""Unit and end-to-end WebSocket tests for scripts/input_agent.py."""

from __future__ import annotations

import asyncio
import ctypes
import json
import os
import sys
import unittest
from pathlib import Path
from typing import Any

import aiohttp
from aiohttp import web

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import input_agent  # noqa: E402


class MockInputBackend:
    def __init__(self) -> None:
        self.events: list[tuple[Any, ...]] = []

    def move_abs(self, ax: int, ay: int) -> None:
        self.events.append(("move", ax, ay))

    def mouse_button(self, button: str, down: bool, ax: int | None = None, ay: int | None = None) -> None:
        self.events.append(("button", button, down, ax, ay))

    def mouse_wheel(self, dx: int, dy: int) -> None:
        self.events.append(("wheel", dx, dy))

    def key_scancode(self, scancode: int, extended: bool, down: bool) -> None:
        self.events.append(("key", scancode, extended, down))

    def send_text(self, text: str) -> None:
        self.events.append(("text", text))


class TestInputAgentCore(unittest.TestCase):
    def test_win64_input_struct_size(self) -> None:
        if os.name == "nt" and ctypes.sizeof(ctypes.c_void_p) == 8:
            self.assertEqual(ctypes.sizeof(input_agent.INPUT), 40)

    def test_coordinate_mapping_4k_and_negative_secondary(self) -> None:
        displays = [
            {"index": 0, "left": 0, "top": 0, "width": 3840, "height": 2160},
            {"index": 1, "left": -1920, "top": 0, "width": 1920, "height": 1080},
        ]
        vdesk = {"left": -1920, "top": 0, "width": 5760, "height": 2160}

        # Center of left 1920x1080 secondary monitor -> physical approx (-960, 540)
        ax, ay, px, py = input_agent.map_normalized_to_virtual(0.5, 0.5, displays[1], vdesk)
        self.assertLessEqual(abs(px - (-960)), 1)
        self.assertLessEqual(abs(py - 540), 1)
        self.assertTrue(0 <= ax <= 65535 and 0 <= ay <= 65535)

        # Corners of 4K primary monitor
        ax0, ay0, px0, py0 = input_agent.map_normalized_to_virtual(0.0, 0.0, displays[0], vdesk)
        self.assertEqual((px0, py0), (0, 0))
        self.assertGreater(ax0, 0)
        self.assertEqual(ay0, 0)

        ax1, ay1, px1, py1 = input_agent.map_normalized_to_virtual(1.0, 1.0, displays[0], vdesk)
        self.assertEqual((px1, py1), (3839, 2159))
        self.assertEqual((ax1, ay1), (65535, 65535))

        # Invalid/non-finite/out-of-bounds inputs rejected
        for bad_u, bad_v in [(-0.01, 0.5), (1.01, 0.5), (float("nan"), 0.5), (float("inf"), 0.5)]:
            with self.assertRaises(ValueError):
                input_agent.map_normalized_to_virtual(bad_u, bad_v, displays[0], vdesk)

    def test_held_input_tracker_releases_lifo(self) -> None:
        backend = MockInputBackend()
        tracker = input_agent.HeldInputTracker()
        tracker.press_key(0x1D, False)  # CtrlLeft
        tracker.press_key(0x38, False)  # AltLeft
        tracker.press_mouse("left")
        released = tracker.release_all(backend)
        self.assertEqual(len(tracker), 0)
        self.assertEqual(
            released,
            [("mouse", "left"), ("key", (0x38, False)), ("key", (0x1D, False))],
        )
        self.assertEqual(
            backend.events,
            [
                ("button", "left", False, None, None),
                ("key", 0x38, False, False),
                ("key", 0x1D, False, False),
            ],
        )


class TestInputAgentWebSocket(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self) -> None:
        self.backend = MockInputBackend()
        self.displays = [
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
        self.vdesk = {"left": 0, "top": 0, "width": 1920, "height": 1080}

        def enum_fn():
            h = input_agent.compute_topology_hash(self.displays, self.vdesk)
            return self.displays, self.vdesk, h

        self.cfg = {
            "enabled": True,
            "listen_host": "127.0.0.1",
            "listen_port": 0,
            "token": "secret-test-token-123456",
            "allowed_origins": [],
            "allowed_displays": [],
            "allow_text": True,
            "heartbeat_timeout_s": 1.0,  # short for test
            "idle_timeout_s": 60.0,
            "max_lease_s": 60.0,
            "max_moves_per_sec": 100,
        }
        self.server = input_agent.ControlServer(self.cfg, backend=self.backend, display_enumerator=enum_fn)
        self.runner = web.AppRunner(self.server.app)
        await self.runner.setup()
        self.site = web.TCPSite(self.runner, "127.0.0.1", 0)
        await self.site.start()
        self.port = self.site._server.sockets[0].getsockname()[1]
        self.url = f"http://127.0.0.1:{self.port}/control/v1"
        self.health_url = f"http://127.0.0.1:{self.port}/control/health"
        self.session = aiohttp.ClientSession()

    async def asyncTearDown(self) -> None:
        await self.session.close()
        await self.runner.cleanup()

    async def test_auth_failure_lockout(self) -> None:
        for i in range(input_agent.MAX_AUTH_FAILURES):
            async with self.session.ws_connect(self.url) as ws:
                await ws.send_json({"type": "auth", "token": "wrong", "display_index": 0})
                resp = await ws.receive_json()
                self.assertEqual(resp["type"], "denied")
                if i < input_agent.MAX_AUTH_FAILURES - 1:
                    self.assertEqual(resp["reason"], "invalid_token")
                else:
                    self.assertEqual(resp["reason"], "locked_out")

        # Even valid token is now locked out
        async with self.session.ws_connect(self.url) as ws:
            await ws.send_json({"type": "auth", "token": self.cfg["token"], "display_index": 0})
            resp = await ws.receive_json()
            self.assertEqual(resp["type"], "denied")
            self.assertEqual(resp["reason"], "locked_out")

    async def test_exclusive_lease_events_and_lifo_release_on_disconnect(self) -> None:
        async with self.session.ws_connect(self.url) as ws1:
            await ws1.send_json({"type": "auth", "token": self.cfg["token"], "display_index": 0})
            granted = await ws1.receive_json()
            self.assertEqual(granted["type"], "granted")

            # Second client gets busy
            async with self.session.ws_connect(self.url) as ws2:
                await ws2.send_json({"type": "auth", "token": self.cfg["token"], "display_index": 0})
                denied = await ws2.receive_json()
                self.assertEqual(denied["type"], "denied")
                self.assertEqual(denied["reason"], "busy")

            await ws1.send_json({"type": "move", "u": 0.5, "v": 0.5})
            await ws1.send_json({"type": "button", "button": "left", "down": True, "u": 0.5, "v": 0.5})
            await ws1.send_json({"type": "wheel", "dx": 0, "dy": -120})
            await ws1.send_json({"type": "key", "code": "ControlLeft", "down": True})
            await ws1.send_json({"type": "hotkey", "name": "win_d"})
            await ws1.send_json({"type": "text", "text": "你好 😀\n"})
            await ws1.send_json({"type": "heartbeat", "seq": 7})
            ack = await ws1.receive_json()
            self.assertEqual(ack["type"], "ack")
            self.assertEqual(ack["seq"], 7)

        # After ws1 disconnects, held inputs must be released LIFO (CtrlLeft up, then left mouse up)
        await asyncio.sleep(0.1)
        self.assertTrue(any(e[0] == "text" and e[1] == "你好 😀\n" for e in self.backend.events))
        tail = self.backend.events[-2:]
        self.assertEqual(
            tail,
            [("key", 0x1D, False, False), ("button", "left", False, None, None)],
        )

    async def test_heartbeat_timeout_revokes(self) -> None:
        async with self.session.ws_connect(self.url) as ws:
            await ws.send_json({"type": "auth", "token": self.cfg["token"], "display_index": 0})
            granted = await ws.receive_json()
            self.assertEqual(granted["type"], "granted")
            await ws.send_json({"type": "key", "code": "ShiftLeft", "down": True})
            # Do not send heartbeat -> watchdog revokes within ~1.6s
            msg = await asyncio.wait_for(ws.receive_json(), timeout=3.0)
            self.assertEqual(msg["type"], "revoked")
            self.assertEqual(msg["reason"], "heartbeat_timeout")
        self.assertEqual(self.backend.events[-1], ("key", 0x2A, False, False))

    async def test_topology_change_revokes(self) -> None:
        async with self.session.ws_connect(self.url) as ws:
            await ws.send_json({"type": "auth", "token": self.cfg["token"], "display_index": 0})
            granted = await ws.receive_json()
            self.assertEqual(granted["type"], "granted")
            # Change display resolution -> topology hash changes
            self.displays[0]["width"] = 2560
            self.vdesk["width"] = 2560
            await ws.send_json({"type": "move", "u": 0.5, "v": 0.5})
            msg = await asyncio.wait_for(ws.receive_json(), timeout=2.0)
            self.assertEqual(msg["type"], "revoked")
            self.assertEqual(msg["reason"], "topology_changed")


if __name__ == "__main__":
    unittest.main()
