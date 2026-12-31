"""Lightweight single-process remote keyboard/mouse agent for remote_desk (Branch B).

Uses aiohttp WebSocket (/control/v1) + Win32 SendInput. Designed to run locally on
127.0.0.1:1985 behind Tailscale Serve (`--set-path /control/v1`), with no extra
gateway process or named-pipe IPC.
"""

from __future__ import annotations

import argparse
import asyncio
import ctypes
import hashlib
import hmac
import json
import logging
import math
import os
import signal
import sys
import time
import uuid
from ctypes import wintypes
from pathlib import Path
from typing import Any, Callable

from aiohttp import WSMsgType, web

LOGGER = logging.getLogger("input_agent")

PLACEHOLDER_TOKENS = {"", "change-this-control-token", "change-me-now"}
MAX_TEXT_LENGTH = 1024
MAX_WS_MESSAGE_BYTES = 16384
MAX_AUTH_FAILURES = 5
AUTH_LOCKOUT_SECONDS = 60.0
AUTH_TIMEOUT_SECONDS = 5.0
WATCHDOG_INTERVAL_SECONDS = 0.5

# Win32 SendInput constants
INPUT_MOUSE = 0
INPUT_KEYBOARD = 1

MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_LEFTDOWN = 0x0002
MOUSEEVENTF_LEFTUP = 0x0004
MOUSEEVENTF_RIGHTDOWN = 0x0008
MOUSEEVENTF_RIGHTUP = 0x0010
MOUSEEVENTF_MIDDLEDOWN = 0x0020
MOUSEEVENTF_MIDDLEUP = 0x0040
MOUSEEVENTF_WHEEL = 0x0800
MOUSEEVENTF_HWHEEL = 0x01000
MOUSEEVENTF_VIRTUALDESK = 0x4000
MOUSEEVENTF_ABSOLUTE = 0x8000

KEYEVENTF_EXTENDEDKEY = 0x0001
KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004
KEYEVENTF_SCANCODE = 0x0008

# 64-bit safe ctypes structures for Win32 SendInput
ULONG_PTR = ctypes.c_uint64 if ctypes.sizeof(ctypes.c_void_p) == 8 else ctypes.c_uint32


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", wintypes.LONG),
        ("dy", wintypes.LONG),
        ("mouseData", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    ]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", wintypes.WORD),
        ("wScan", wintypes.WORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ULONG_PTR),
    ]


class HARDWAREINPUT(ctypes.Structure):
    _fields_ = [
        ("uMsg", wintypes.DWORD),
        ("wParamL", wintypes.WORD),
        ("wParamH", wintypes.WORD),
    ]


class _INPUT_UNION(ctypes.Union):
    _fields_ = [
        ("mi", MOUSEINPUT),
        ("ki", KEYBDINPUT),
        ("hi", HARDWAREINPUT),
    ]


class INPUT(ctypes.Structure):
    _anonymous_ = ("_union",)
    _fields_ = [
        ("type", wintypes.DWORD),
        ("_union", _INPUT_UNION),
    ]


# Browser KeyboardEvent.code -> (Windows Set-1 scancode, is_extended)
CODE_TO_SCANCODE: dict[str, tuple[int, bool]] = {
    "Escape": (0x01, False),
    "Digit1": (0x02, False),
    "Digit2": (0x03, False),
    "Digit3": (0x04, False),
    "Digit4": (0x05, False),
    "Digit5": (0x06, False),
    "Digit6": (0x07, False),
    "Digit7": (0x08, False),
    "Digit8": (0x09, False),
    "Digit9": (0x0A, False),
    "Digit0": (0x0B, False),
    "Minus": (0x0C, False),
    "Equal": (0x0D, False),
    "Backspace": (0x0E, False),
    "Tab": (0x0F, False),
    "KeyQ": (0x10, False),
    "KeyW": (0x11, False),
    "KeyE": (0x12, False),
    "KeyR": (0x13, False),
    "KeyT": (0x14, False),
    "KeyY": (0x15, False),
    "KeyU": (0x16, False),
    "KeyI": (0x17, False),
    "KeyO": (0x18, False),
    "KeyP": (0x19, False),
    "BracketLeft": (0x1A, False),
    "BracketRight": (0x1B, False),
    "Enter": (0x1C, False),
    "ControlLeft": (0x1D, False),
    "KeyA": (0x1E, False),
    "KeyS": (0x1F, False),
    "KeyD": (0x20, False),
    "KeyF": (0x21, False),
    "KeyG": (0x22, False),
    "KeyH": (0x23, False),
    "KeyJ": (0x24, False),
    "KeyK": (0x25, False),
    "KeyL": (0x26, False),
    "Semicolon": (0x27, False),
    "Quote": (0x28, False),
    "Backquote": (0x29, False),
    "ShiftLeft": (0x2A, False),
    "Backslash": (0x2B, False),
    "KeyZ": (0x2C, False),
    "KeyX": (0x2D, False),
    "KeyC": (0x2E, False),
    "KeyV": (0x2F, False),
    "KeyB": (0x30, False),
    "KeyN": (0x31, False),
    "KeyM": (0x32, False),
    "Comma": (0x33, False),
    "Period": (0x34, False),
    "Slash": (0x35, False),
    "ShiftRight": (0x36, False),
    "NumpadMultiply": (0x37, False),
    "AltLeft": (0x38, False),
    "Space": (0x39, False),
    "CapsLock": (0x3A, False),
    "F1": (0x3B, False),
    "F2": (0x3C, False),
    "F3": (0x3D, False),
    "F4": (0x3E, False),
    "F5": (0x3F, False),
    "F6": (0x40, False),
    "F7": (0x41, False),
    "F8": (0x42, False),
    "F9": (0x43, False),
    "F10": (0x44, False),
    "NumLock": (0x45, False),
    "ScrollLock": (0x46, False),
    "Numpad7": (0x47, False),
    "Numpad8": (0x48, False),
    "Numpad9": (0x49, False),
    "NumpadSubtract": (0x4A, False),
    "Numpad4": (0x4B, False),
    "Numpad5": (0x4C, False),
    "Numpad6": (0x4D, False),
    "NumpadAdd": (0x4E, False),
    "Numpad1": (0x4F, False),
    "Numpad2": (0x50, False),
    "Numpad3": (0x51, False),
    "Numpad0": (0x52, False),
    "NumpadDecimal": (0x53, False),
    "F11": (0x57, False),
    "F12": (0x58, False),
    # Extended keys
    "NumpadEnter": (0x1C, True),
    "ControlRight": (0x1D, True),
    "NumpadDivide": (0x35, True),
    "PrintScreen": (0x37, True),
    "AltRight": (0x38, True),
    "Home": (0x47, True),
    "ArrowUp": (0x48, True),
    "PageUp": (0x49, True),
    "ArrowLeft": (0x4B, True),
    "ArrowRight": (0x4D, True),
    "End": (0x4F, True),
    "ArrowDown": (0x50, True),
    "PageDown": (0x51, True),
    "Insert": (0x52, True),
    "Delete": (0x53, True),
    "MetaLeft": (0x5B, True),
    "MetaRight": (0x5C, True),
    "ContextMenu": (0x5D, True),
}

ALLOWED_HOTKEYS: dict[str, list[str]] = {
    "win": ["MetaLeft"],
    "alt_tab": ["AltLeft", "Tab"],
    "ctrl_shift_esc": ["ControlLeft", "ShiftLeft", "Escape"],
    "win_d": ["MetaLeft", "KeyD"],
    "alt_f4": ["AltLeft", "F4"],
    "win_tab": ["MetaLeft", "Tab"],
    "ctrl_c": ["ControlLeft", "KeyC"],
    "ctrl_v": ["ControlLeft", "KeyV"],
    "ctrl_a": ["ControlLeft", "KeyA"],
    "ctrl_z": ["ControlLeft", "KeyZ"],
}

MOUSE_BUTTON_FLAGS: dict[str, tuple[int, int]] = {
    "left": (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP),
    "right": (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP),
    "middle": (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP),
}


def enable_per_monitor_dpi() -> None:
    if os.name != "nt":
        return
    try:
        ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))
        return
    except Exception:
        pass
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(2)
        return
    except Exception:
        pass
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass


def compute_topology_hash(displays: list[dict[str, Any]], virtual_desktop: dict[str, int]) -> str:
    payload = {
        "displays": [
            (
                int(d.get("index", 0)),
                str(d.get("device_name", "")),
                int(d["left"]),
                int(d["top"]),
                int(d["width"]),
                int(d["height"]),
                int(d.get("orientation", 0)),
            )
            for d in displays
        ],
        "virtual": (
            int(virtual_desktop["left"]),
            int(virtual_desktop["top"]),
            int(virtual_desktop["width"]),
            int(virtual_desktop["height"]),
        ),
    }
    raw = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()[:16]


def enumerate_displays() -> tuple[list[dict[str, Any]], dict[str, int], str]:
    """Enumerate active displays with physical pixel coordinates (primary first)."""
    if os.name != "nt":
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
        vdesk = {"left": 0, "top": 0, "width": 1920, "height": 1080}
        return displays, vdesk, compute_topology_hash(displays, vdesk)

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
    raw: list[dict[str, Any]] = []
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
        raw.append(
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
    if not raw:
        raise RuntimeError("No active display monitors detected")

    raw.sort(key=lambda d: (0 if d["is_primary"] else 1, d["left"], d["top"], d["device_name"]))
    displays = [{"index": i, **d} for i, d in enumerate(raw)]
    min_x = min(d["left"] for d in displays)
    min_y = min(d["top"] for d in displays)
    max_x = max(d["left"] + d["width"] for d in displays)
    max_y = max(d["top"] + d["height"] for d in displays)
    vdesk = {
        "left": int(min_x),
        "top": int(min_y),
        "width": int(max_x - min_x),
        "height": int(max_y - min_y),
    }
    return displays, vdesk, compute_topology_hash(displays, vdesk)


def map_normalized_to_virtual(
    u: float,
    v: float,
    display: dict[str, Any],
    virtual_desktop: dict[str, int],
) -> tuple[int, int, int, int]:
    """Map normalized [0, 1] display coords to Win32 absolute virtual coords [0, 65535].

    Returns (ax, ay, phys_x, phys_y). Raises ValueError on invalid/non-finite inputs.
    """
    if isinstance(u, bool) or isinstance(v, bool):
        raise ValueError("Coordinates must be numeric")
    uf = float(u)
    vf = float(v)
    if not (math.isfinite(uf) and math.isfinite(vf)):
        raise ValueError("Coordinates must be finite")
    if uf < 0.0 or uf > 1.0 or vf < 0.0 or vf > 1.0:
        raise ValueError("Coordinates out of [0, 1] bounds")

    sw = int(display["width"])
    sh = int(display["height"])
    vw = int(virtual_desktop["width"])
    vh = int(virtual_desktop["height"])
    if sw < 2 or sh < 2 or vw < 2 or vh < 2:
        raise ValueError("Display geometry is invalid")

    phys_x = int(display["left"]) + round(uf * (sw - 1))
    phys_y = int(display["top"]) + round(vf * (sh - 1))

    ax = round(65535.0 * (phys_x - int(virtual_desktop["left"])) / (vw - 1))
    ay = round(65535.0 * (phys_y - int(virtual_desktop["top"])) / (vh - 1))
    ax = max(0, min(65535, int(ax)))
    ay = max(0, min(65535, int(ay)))
    return ax, ay, int(phys_x), int(phys_y)


class Win32InputBackend:
    """Real Win32 SendInput backend."""

    def __init__(self) -> None:
        if os.name != "nt":
            raise RuntimeError("Win32InputBackend requires Windows")
        self._user32 = ctypes.windll.user32
        self._user32.SendInput.argtypes = (wintypes.UINT, ctypes.POINTER(INPUT), ctypes.c_int)
        self._user32.SendInput.restype = wintypes.UINT

    def _send_batch(self, items: list[INPUT]) -> int:
        if not items:
            return 0
        arr_type = INPUT * len(items)
        arr = arr_type(*items)
        sent = self._user32.SendInput(len(items), arr, ctypes.sizeof(INPUT))
        if sent != len(items):
            LOGGER.debug("SendInput partial send: %d/%d", sent, len(items))
        return int(sent)

    def move_abs(self, ax: int, ay: int) -> None:
        inp = INPUT()
        inp.type = INPUT_MOUSE
        inp.mi = MOUSEINPUT(
            dx=int(ax),
            dy=int(ay),
            mouseData=0,
            dwFlags=MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
            time=0,
            dwExtraInfo=0,
        )
        self._send_batch([inp])

    def mouse_button(self, button: str, down: bool, ax: int | None = None, ay: int | None = None) -> None:
        flags_pair = MOUSE_BUTTON_FLAGS.get(button)
        if not flags_pair:
            return
        btn_flag = flags_pair[0] if down else flags_pair[1]
        if ax is not None and ay is not None:
            flags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | btn_flag
            dx, dy = int(ax), int(ay)
        else:
            flags = btn_flag
            dx, dy = 0, 0
        inp = INPUT()
        inp.type = INPUT_MOUSE
        inp.mi = MOUSEINPUT(dx=dx, dy=dy, mouseData=0, dwFlags=flags, time=0, dwExtraInfo=0)
        self._send_batch([inp])

    def mouse_wheel(self, dx: int, dy: int) -> None:
        items: list[INPUT] = []
        if dy:
            inp = INPUT()
            inp.type = INPUT_MOUSE
            inp.mi = MOUSEINPUT(
                dx=0,
                dy=0,
                mouseData=ctypes.c_uint32(int(dy)).value,
                dwFlags=MOUSEEVENTF_WHEEL,
                time=0,
                dwExtraInfo=0,
            )
            items.append(inp)
        if dx:
            inp = INPUT()
            inp.type = INPUT_MOUSE
            inp.mi = MOUSEINPUT(
                dx=0,
                dy=0,
                mouseData=ctypes.c_uint32(int(dx)).value,
                dwFlags=MOUSEEVENTF_HWHEEL,
                time=0,
                dwExtraInfo=0,
            )
            items.append(inp)
        self._send_batch(items)

    def key_scancode(self, scancode: int, extended: bool, down: bool) -> None:
        flags = KEYEVENTF_SCANCODE
        if extended:
            flags |= KEYEVENTF_EXTENDEDKEY
        if not down:
            flags |= KEYEVENTF_KEYUP
        inp = INPUT()
        inp.type = INPUT_KEYBOARD
        inp.ki = KEYBDINPUT(wVk=0, wScan=int(scancode), dwFlags=flags, time=0, dwExtraInfo=0)
        self._send_batch([inp])

    def send_text(self, text: str) -> None:
        normalized = text.replace("\r\n", "\n").replace("\r", "\n")
        items: list[INPUT] = []
        for ch in normalized:
            if ch == "\n":
                for is_down in (True, False):
                    inp = INPUT()
                    inp.type = INPUT_KEYBOARD
                    flags = KEYEVENTF_SCANCODE | (0 if is_down else KEYEVENTF_KEYUP)
                    inp.ki = KEYBDINPUT(wVk=0, wScan=0x1C, dwFlags=flags, time=0, dwExtraInfo=0)
                    items.append(inp)
            else:
                raw_u16 = ch.encode("utf-16-le")
                for i in range(0, len(raw_u16), 2):
                    code_unit = int.from_bytes(raw_u16[i : i + 2], "little")
                    for is_down in (True, False):
                        inp = INPUT()
                        inp.type = INPUT_KEYBOARD
                        flags = KEYEVENTF_UNICODE | (0 if is_down else KEYEVENTF_KEYUP)
                        inp.ki = KEYBDINPUT(wVk=0, wScan=code_unit, dwFlags=flags, time=0, dwExtraInfo=0)
                        items.append(inp)
        # Send in moderate batches to avoid overflowing OS input queue.
        for start in range(0, len(items), 64):
            self._send_batch(items[start : start + 64])


class HeldInputTracker:
    """Tracks currently pressed mouse buttons and keys, releasing in strict LIFO order."""

    def __init__(self) -> None:
        self._stack: list[tuple[str, Any]] = []

    def __len__(self) -> int:
        return len(self._stack)

    def press_mouse(self, button: str) -> None:
        entry = ("mouse", button)
        if entry in self._stack:
            self._stack.remove(entry)
        self._stack.append(entry)

    def release_mouse(self, button: str) -> None:
        entry = ("mouse", button)
        if entry in self._stack:
            self._stack.remove(entry)

    def press_key(self, scancode: int, extended: bool) -> None:
        entry = ("key", (int(scancode), bool(extended)))
        if entry in self._stack:
            self._stack.remove(entry)
        self._stack.append(entry)

    def release_key(self, scancode: int, extended: bool) -> None:
        entry = ("key", (int(scancode), bool(extended)))
        if entry in self._stack:
            self._stack.remove(entry)

    def release_all(self, backend: Any) -> list[tuple[str, Any]]:
        released: list[tuple[str, Any]] = []
        while self._stack:
            kind, value = self._stack.pop()
            released.append((kind, value))
            try:
                if kind == "mouse":
                    backend.mouse_button(value, False, None, None)
                elif kind == "key":
                    scancode, extended = value
                    backend.key_scancode(scancode, extended, False)
            except Exception as exc:
                LOGGER.warning("Failed to release %s %s: %s", kind, value, exc)
        return released


def load_config(config_path: Path) -> dict[str, Any]:
    raw = json.loads(config_path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        raise ValueError("control.json must contain a JSON object")
    cfg = {
        "enabled": bool(raw.get("enabled", False)),
        "listen_host": str(raw.get("listen_host", "127.0.0.1")),
        "listen_port": int(raw.get("listen_port", 1985)),
        "token": str(raw.get("token", "")).strip(),
        "allowed_origins": [str(x).rstrip("/") for x in raw.get("allowed_origins", []) if str(x).strip()],
        "allowed_displays": [int(x) for x in raw.get("allowed_displays", [])],
        "allow_text": bool(raw.get("allow_text", True)),
        "heartbeat_timeout_s": max(2.0, float(raw.get("heartbeat_timeout_s", 5.0))),
        "idle_timeout_s": max(30.0, float(raw.get("idle_timeout_s", 600.0))),
        "max_lease_s": max(60.0, float(raw.get("max_lease_s", 1800.0))),
        "max_moves_per_sec": max(10, int(raw.get("max_moves_per_sec", 90))),
    }
    return cfg


class ControlServer:
    """aiohttp WebSocket server managing a single exclusive remote control lease."""

    def __init__(
        self,
        config: dict[str, Any],
        backend: Any | None = None,
        display_enumerator: Callable[[], tuple[list[dict[str, Any]], dict[str, int], str]] | None = None,
    ) -> None:
        self.config = config
        self.backend = backend if backend is not None else Win32InputBackend()
        self.display_enumerator = display_enumerator or enumerate_displays
        self.tracker = HeldInputTracker()

        self._active_ws: web.WebSocketResponse | None = None
        self._lease_id: str | None = None
        self._display_index: int = 0
        self._topology_hash: str = ""
        self._lease_started_at: float = 0.0
        self._last_heartbeat_at: float = 0.0
        self._last_activity_at: float = 0.0
        self._move_window_start: float = 0.0
        self._move_count_in_window: int = 0
        self._auth_failures: dict[str, tuple[int, float]] = {}

        self.app = web.Application(client_max_size=MAX_WS_MESSAGE_BYTES)
        self.app.router.add_get("/control/health", self.handle_health)
        self.app.router.add_get("/control/v1", self.handle_ws)
        self.app.on_cleanup.append(self._on_cleanup)

    async def _on_cleanup(self, app: web.Application) -> None:
        await self._revoke_active("server_shutdown")

    def _get_displays(self) -> tuple[list[dict[str, Any]], dict[str, int], str]:
        return self.display_enumerator()

    def _is_display_allowed(self, index: int, displays: list[dict[str, Any]]) -> bool:
        if index < 0 or index >= len(displays):
            return False
        allowed = self.config.get("allowed_displays") or []
        return (not allowed) or (index in allowed)

    def _client_ip(self, request: web.Request) -> str:
        # Only trust peer remote address (loopback when behind Tailscale Serve).
        return request.remote or "unknown"

    def _is_locked_out(self, ip: str) -> float:
        entry = self._auth_failures.get(ip)
        if not entry:
            return 0.0
        count, locked_until = entry
        now = time.monotonic()
        if locked_until > now:
            return locked_until - now
        if locked_until > 0:
            self._auth_failures.pop(ip, None)
        return 0.0

    def _record_auth_failure(self, ip: str) -> int:
        count, _ = self._auth_failures.get(ip, (0, 0.0))
        count += 1
        if count >= MAX_AUTH_FAILURES:
            self._auth_failures[ip] = (count, time.monotonic() + AUTH_LOCKOUT_SECONDS)
        else:
            self._auth_failures[ip] = (count, 0.0)
        return count

    def _check_origin(self, request: web.Request) -> bool:
        allowed = self.config.get("allowed_origins") or []
        if not allowed:
            return True
        origin = request.headers.get("Origin", "").rstrip("/")
        if not origin:
            return False
        return origin in allowed

    async def handle_health(self, request: web.Request) -> web.Response:
        try:
            displays, _, topo_hash = self._get_displays()
        except Exception as exc:
            return web.json_response({"ok": False, "error": str(exc)}, status=500)
        public_displays = [
            {
                "index": d["index"],
                "width": d["width"],
                "height": d["height"],
                "is_primary": d["is_primary"],
            }
            for d in displays
        ]
        return web.json_response(
            {
                "ok": True,
                "busy": self._active_ws is not None,
                "displays": public_displays,
                "topology_hash": topo_hash,
                "allow_text": bool(self.config.get("allow_text", True)),
            }
        )

    async def _revoke_active(self, reason: str, ws: web.WebSocketResponse | None = None) -> None:
        target = ws if ws is not None else self._active_ws
        if target is None or target is not self._active_ws:
            return
        lease_id = self._lease_id
        self._active_ws = None
        self._lease_id = None
        self.tracker.release_all(self.backend)
        LOGGER.info("Control lease revoked: lease=%s reason=%s", lease_id, reason)
        if not target.closed:
            try:
                await target.send_json({"type": "revoked", "lease_id": lease_id, "reason": reason})
            except Exception:
                pass
            try:
                await target.close()
            except Exception:
                pass

    async def _watchdog_loop(self, ws: web.WebSocketResponse, lease_id: str) -> None:
        try:
            while self._active_ws is ws and self._lease_id == lease_id and not ws.closed:
                await asyncio.sleep(WATCHDOG_INTERVAL_SECONDS)
                if self._active_ws is not ws or self._lease_id != lease_id:
                    return
                now = time.monotonic()
                if now - self._last_heartbeat_at > self.config["heartbeat_timeout_s"]:
                    await self._revoke_active("heartbeat_timeout", ws)
                    return
                if now - self._last_activity_at > self.config["idle_timeout_s"]:
                    await self._revoke_active("idle_timeout", ws)
                    return
                if now - self._lease_started_at > self.config["max_lease_s"]:
                    await self._revoke_active("lease_expired", ws)
                    return
                try:
                    _, _, current_hash = self._get_displays()
                except Exception:
                    await self._revoke_active("display_error", ws)
                    return
                if current_hash != self._topology_hash:
                    await self._revoke_active("topology_changed", ws)
                    return
        except asyncio.CancelledError:
            return

    def _allow_move(self) -> bool:
        now = time.monotonic()
        if now - self._move_window_start >= 1.0:
            self._move_window_start = now
            self._move_count_in_window = 0
        if self._move_count_in_window >= self.config["max_moves_per_sec"]:
            return False
        self._move_count_in_window += 1
        return True

    async def handle_ws(self, request: web.Request) -> web.WebSocketResponse:
        if not self._check_origin(request):
            return web.Response(status=403, text="Forbidden origin")

        ws = web.WebSocketResponse(max_msg_size=MAX_WS_MESSAGE_BYTES, heartbeat=None)
        await ws.prepare(request)
        ip = self._client_ip(request)
        watchdog_task: asyncio.Task[None] | None = None

        try:
            # 1. Authenticate first message within AUTH_TIMEOUT_SECONDS
            try:
                msg = await ws.receive(timeout=AUTH_TIMEOUT_SECONDS)
            except asyncio.TimeoutError:
                await ws.send_json({"type": "denied", "reason": "auth_timeout"})
                await ws.close()
                return ws

            if msg.type != WSMsgType.TEXT:
                await ws.send_json({"type": "denied", "reason": "invalid_auth_message"})
                await ws.close()
                return ws

            remaining_lock = self._is_locked_out(ip)
            if remaining_lock > 0:
                await ws.send_json(
                    {
                        "type": "denied",
                        "reason": "locked_out",
                        "retry_after_s": round(remaining_lock, 1),
                    }
                )
                await ws.close()
                return ws

            try:
                auth = json.loads(msg.data)
            except Exception:
                await ws.send_json({"type": "denied", "reason": "invalid_json"})
                await ws.close()
                return ws

            if not isinstance(auth, dict) or auth.get("type") != "auth":
                await ws.send_json({"type": "denied", "reason": "auth_required"})
                await ws.close()
                return ws

            expected_token = self.config.get("token", "")
            supplied_token = str(auth.get("token", ""))
            if expected_token in PLACEHOLDER_TOKENS or not hmac.compare_digest(supplied_token, expected_token):
                fails = self._record_auth_failure(ip)
                LOGGER.warning("Control auth failed from %s (count=%d)", ip, fails)
                reason = "locked_out" if fails >= MAX_AUTH_FAILURES else "invalid_token"
                await ws.send_json({"type": "denied", "reason": reason})
                await ws.close()
                return ws

            self._auth_failures.pop(ip, None)

            # 2. Check exclusive lease
            if self._active_ws is not None:
                await ws.send_json({"type": "denied", "reason": "busy"})
                await ws.close()
                return ws

            # 3. Validate display geometry and allowlist
            displays, vdesk, topo_hash = self._get_displays()
            try:
                req_idx = int(auth.get("display_index", 0))
            except (TypeError, ValueError):
                await ws.send_json({"type": "denied", "reason": "invalid_display"})
                await ws.close()
                return ws

            if not self._is_display_allowed(req_idx, displays):
                await ws.send_json({"type": "denied", "reason": "display_not_allowed"})
                await ws.close()
                return ws

            # 4. Grant lease
            lease_id = uuid.uuid4().hex
            now = time.monotonic()
            self._active_ws = ws
            self._lease_id = lease_id
            self._display_index = req_idx
            self._topology_hash = topo_hash
            self._lease_started_at = now
            self._last_heartbeat_at = now
            self._last_activity_at = now
            self._move_window_start = now
            self._move_count_in_window = 0

            display = displays[req_idx]
            public_displays = [
                {
                    "index": d["index"],
                    "width": d["width"],
                    "height": d["height"],
                    "is_primary": d["is_primary"],
                }
                for d in displays
            ]
            LOGGER.info("Control lease granted: lease=%s ip=%s display=%d", lease_id, ip, req_idx)
            await ws.send_json(
                {
                    "type": "granted",
                    "lease_id": lease_id,
                    "display": public_displays[req_idx],
                    "displays": public_displays,
                    "topology_hash": topo_hash,
                    "heartbeat_timeout_s": self.config["heartbeat_timeout_s"],
                    "max_lease_s": self.config["max_lease_s"],
                    "allow_text": bool(self.config.get("allow_text", True)),
                }
            )

            watchdog_task = asyncio.create_task(self._watchdog_loop(ws, lease_id))

            # 5. Input event loop
            async for ws_msg in ws:
                if self._active_ws is not ws:
                    break
                if ws_msg.type != WSMsgType.TEXT:
                    if ws_msg.type in (WSMsgType.CLOSE, WSMsgType.ERROR):
                        break
                    continue

                try:
                    evt = json.loads(ws_msg.data)
                except Exception:
                    continue
                if not isinstance(evt, dict):
                    continue

                etype = evt.get("type")
                msg_now = time.monotonic()

                if etype == "heartbeat":
                    self._last_heartbeat_at = msg_now
                    await ws.send_json(
                        {
                            "type": "ack",
                            "lease_id": lease_id,
                            "seq": evt.get("seq"),
                        }
                    )
                    continue

                if etype == "release":
                    await self._revoke_active("client_release", ws)
                    break

                # Refresh display state on topology-sensitive events
                displays, vdesk, current_hash = self._get_displays()
                if current_hash != self._topology_hash:
                    await self._revoke_active("topology_changed", ws)
                    break

                if etype == "switch_display":
                    try:
                        new_idx = int(evt.get("display_index"))
                    except (TypeError, ValueError):
                        await ws.send_json({"type": "error", "reason": "invalid_display"})
                        continue
                    if not self._is_display_allowed(new_idx, displays):
                        await ws.send_json({"type": "error", "reason": "display_not_allowed"})
                        continue
                    # Release any held keys/buttons before changing target monitor.
                    self.tracker.release_all(self.backend)
                    self._display_index = new_idx
                    self._last_activity_at = msg_now
                    await ws.send_json(
                        {
                            "type": "display_switched",
                            "display": {
                                "index": displays[new_idx]["index"],
                                "width": displays[new_idx]["width"],
                                "height": displays[new_idx]["height"],
                                "is_primary": displays[new_idx]["is_primary"],
                            },
                        }
                    )
                    continue

                display = displays[self._display_index]

                if etype == "move":
                    if not self._allow_move():
                        continue
                    try:
                        ax, ay, _, _ = map_normalized_to_virtual(evt["u"], evt["v"], display, vdesk)
                    except (KeyError, ValueError):
                        continue
                    self._last_activity_at = msg_now
                    self.backend.move_abs(ax, ay)

                elif etype == "button":
                    btn = str(evt.get("button", ""))
                    if btn not in MOUSE_BUTTON_FLAGS:
                        continue
                    down = bool(evt.get("down", False))
                    ax = ay = None
                    if "u" in evt and "v" in evt:
                        try:
                            ax, ay, _, _ = map_normalized_to_virtual(evt["u"], evt["v"], display, vdesk)
                        except ValueError:
                            continue
                    self._last_activity_at = msg_now
                    if down:
                        self.tracker.press_mouse(btn)
                    else:
                        self.tracker.release_mouse(btn)
                    self.backend.mouse_button(btn, down, ax, ay)

                elif etype == "wheel":
                    try:
                        dx = int(evt.get("dx", 0))
                        dy = int(evt.get("dy", 0))
                    except (TypeError, ValueError):
                        continue
                    dx = max(-1200, min(1200, dx))
                    dy = max(-1200, min(1200, dy))
                    if dx or dy:
                        self._last_activity_at = msg_now
                        self.backend.mouse_wheel(dx, dy)

                elif etype == "key":
                    code = str(evt.get("code", ""))
                    sc_info = CODE_TO_SCANCODE.get(code)
                    if sc_info is None:
                        continue
                    scancode, extended = sc_info
                    down = bool(evt.get("down", False))
                    self._last_activity_at = msg_now
                    if down:
                        self.tracker.press_key(scancode, extended)
                    else:
                        self.tracker.release_key(scancode, extended)
                    self.backend.key_scancode(scancode, extended, down)

                elif etype == "hotkey":
                    name = str(evt.get("name", ""))
                    combo = ALLOWED_HOTKEYS.get(name)
                    if not combo:
                        continue
                    self._last_activity_at = msg_now
                    pressed: list[tuple[int, bool]] = []
                    for code in combo:
                        sc_info = CODE_TO_SCANCODE.get(code)
                        if sc_info is None:
                            continue
                        scancode, extended = sc_info
                        self.backend.key_scancode(scancode, extended, True)
                        pressed.append((scancode, extended))
                    for scancode, extended in reversed(pressed):
                        self.backend.key_scancode(scancode, extended, False)

                elif etype == "text":
                    if not self.config.get("allow_text", True):
                        await ws.send_json({"type": "error", "reason": "text_disabled"})
                        continue
                    text = evt.get("text", "")
                    if not isinstance(text, str) or not text:
                        continue
                    if len(text) > MAX_TEXT_LENGTH:
                        await ws.send_json({"type": "error", "reason": "text_too_long"})
                        continue
                    self._last_activity_at = msg_now
                    self.backend.send_text(text)

        except Exception as exc:
            LOGGER.warning("Control WebSocket error: %s", exc)
        finally:
            if watchdog_task is not None:
                watchdog_task.cancel()
                try:
                    await watchdog_task
                except asyncio.CancelledError:
                    pass
            if self._active_ws is ws:
                await self._revoke_active("disconnect", ws)
            elif not ws.closed:
                await ws.close()

        return ws


def main() -> int:
    parser = argparse.ArgumentParser(description="remote_desk single-process WebSocket input agent")
    parser.add_argument(
        "--config",
        default=str(Path(__file__).resolve().parent.parent / "control.json"),
        help="Path to control.json",
    )
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )

    cfg_path = Path(args.config)
    if not cfg_path.is_file():
        LOGGER.error("Config not found: %s (run scripts/run_control.ps1 -InitConfig)", cfg_path)
        return 2

    cfg = load_config(cfg_path)
    if not cfg["enabled"]:
        LOGGER.error("control.json has enabled=false; exiting.")
        return 2
    if cfg["token"] in PLACEHOLDER_TOKENS:
        LOGGER.error("Refusing to start with empty or placeholder token in control.json.")
        return 2

    enable_per_monitor_dpi()
    if os.name == "nt" and ctypes.sizeof(ctypes.c_void_p) == 8:
        if ctypes.sizeof(INPUT) != 40:
            LOGGER.error("Unexpected 64-bit INPUT struct size: %d (expected 40)", ctypes.sizeof(INPUT))
            return 3

    server = ControlServer(cfg)
    LOGGER.info(
        "Starting input_agent on %s:%d (allow_text=%s)",
        cfg["listen_host"],
        cfg["listen_port"],
        cfg["allow_text"],
    )

    def _handle_sig(signum: int, frame: Any) -> None:
        raise KeyboardInterrupt

    for sig_name in ("SIGINT", "SIGTERM"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                signal.signal(sig, _handle_sig)
            except ValueError:
                pass

    web.run_app(server.app, host=cfg["listen_host"], port=cfg["listen_port"], print=None)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
