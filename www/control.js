(function (root, factory) {
  "use strict";
  const api = factory();
  if (typeof module === "object" && module.exports) {
    module.exports = api;
  } else {
    root.mapClientPointToNormalized = api.mapClientPointToNormalized;
    root.RemoteControlClient = api.RemoteControlClient;
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  const TOKEN_SESSION_KEY = "rd_control_token_v1";
  const WS_URL_SESSION_KEY = "rd_control_ws_url_v1";
  const MAX_BUFFERED_MOVE_BYTES = 65536;
  const MOVE_INTERVAL_MS = 16; // ~60Hz coalescing

  /**
   * Maps browser CSS client coordinates into normalized [0, 1] coordinates
   * inside the actual displayed video area (object-fit: contain).
   * Never multiplies by devicePixelRatio.
   */
  function mapClientPointToNormalized(clientX, clientY, videoRect, videoWidth, videoHeight) {
    if (!videoRect || !videoWidth || !videoHeight) return null;
    const W = videoRect.width;
    const H = videoRect.height;
    if (!(W > 0 && H > 0 && videoWidth > 0 && videoHeight > 0)) return null;

    const scale = Math.min(W / videoWidth, H / videoHeight);
    const dw = videoWidth * scale;
    const dh = videoHeight * scale;
    const x0 = videoRect.left + (W - dw) / 2;
    const y0 = videoRect.top + (H - dh) / 2;

    const rawU = (clientX - x0) / dw;
    const rawV = (clientY - y0) / dh;
    const inside = rawU >= 0 && rawU <= 1 && rawV >= 0 && rawV <= 1;
    const clampedU = Math.max(0, Math.min(1, rawU));
    const clampedV = Math.max(0, Math.min(1, rawV));

    return { inside, u: rawU, v: rawV, clampedU, clampedV, dw, dh, x0, y0 };
  }

  function defaultWsUrl() {
    if (typeof location === "undefined") return "ws://127.0.0.1:1985/control/v1";
    if (location.protocol === "https:") {
      return `wss://${location.host}/control/v1`;
    }
    return `ws://${location.hostname}:1985/control/v1`;
  }

  class RemoteControlClient {
    constructor(options) {
      this.videoEl = options.videoEl;
      this.cardEl = options.cardEl;
      this.onStateChange = typeof options.onStateChange === "function" ? options.onStateChange : () => {};
      this.onToast = typeof options.onToast === "function" ? options.onToast : () => {};

      this.ws = null;
      this.active = false;
      this.focused = false;
      this.leaseId = null;
      this.display = null;
      this.displays = [];
      this.allowText = true;
      this.heartbeatTimer = null;
      this.heartbeatSeq = 0;
      this.moveTimer = null;
      this.pendingMove = null;
      this.heldButtons = new Set();
      this.dragging = false;

      this._onPointerDown = this._handlePointerDown.bind(this);
      this._onPointerMove = this._handlePointerMove.bind(this);
      this._onPointerUp = this._handlePointerUp.bind(this);
      this._onWheel = this._handleWheel.bind(this);
      this._onContextMenu = (e) => {
        if (this.active) e.preventDefault();
      };
      this._onKeyDown = this._handleKeyDown.bind(this);
      this._onKeyUp = this._handleKeyUp.bind(this);
      this._onBlur = () => {
        if (this.active) this.stop("窗口失去焦点，已释放控制");
      };
      this._onVisibility = () => {
        if (document.hidden && this.active) this.stop("页面已隐藏，已释放控制");
      };
      this._onFullscreenChange = () => {
        this._syncKeyboardLock();
      };
    }

    getSavedToken() {
      try {
        return sessionStorage.getItem(TOKEN_SESSION_KEY) || "";
      } catch (_err) {
        return "";
      }
    }

    getSavedWsUrl() {
      try {
        return sessionStorage.getItem(WS_URL_SESSION_KEY) || defaultWsUrl();
      } catch (_err) {
        return defaultWsUrl();
      }
    }

    saveCredentials(token, wsUrl) {
      try {
        sessionStorage.setItem(TOKEN_SESSION_KEY, token || "");
        if (wsUrl) sessionStorage.setItem(WS_URL_SESSION_KEY, wsUrl);
      } catch (_err) {}
    }

    _syncKeyboardLock() {
      if (!navigator.keyboard || typeof navigator.keyboard.lock !== "function") return;
      try {
        if (this.active && document.fullscreenElement) {
          navigator.keyboard.lock(["AltLeft", "AltRight", "Tab", "MetaLeft", "Escape"]).catch(() => {});
        } else if (typeof navigator.keyboard.unlock === "function") {
          navigator.keyboard.unlock();
        }
      } catch (_err) {}
    }

    _setState(kind, detail) {
      this.cardEl.classList.toggle("control-active", kind === "active");
      this.cardEl.classList.toggle("control-focused", kind === "active" && this.focused);
      this.onStateChange({
        kind,
        detail: detail || "",
        focused: this.focused,
        display: this.display,
        displays: this.displays,
        allowText: this.allowText,
      });
    }

    _send(obj) {
      if (!this.ws || this.ws.readyState !== WebSocket.OPEN) return false;
      try {
        this.ws.send(JSON.stringify(obj));
        return true;
      } catch (_err) {
        return false;
      }
    }

    _bindEvents() {
      this.videoEl.addEventListener("pointerdown", this._onPointerDown);
      window.addEventListener("pointermove", this._onPointerMove);
      window.addEventListener("pointerup", this._onPointerUp);
      window.addEventListener("pointercancel", this._onPointerUp);
      this.videoEl.addEventListener("wheel", this._onWheel, { passive: false });
      this.videoEl.addEventListener("contextmenu", this._onContextMenu);
      window.addEventListener("keydown", this._onKeyDown, true);
      window.addEventListener("keyup", this._onKeyUp, true);
      window.addEventListener("blur", this._onBlur);
      document.addEventListener("visibilitychange", this._onVisibility);
      document.addEventListener("fullscreenchange", this._onFullscreenChange);
    }

    _unbindEvents() {
      this.videoEl.removeEventListener("pointerdown", this._onPointerDown);
      window.removeEventListener("pointermove", this._onPointerMove);
      window.removeEventListener("pointerup", this._onPointerUp);
      window.removeEventListener("pointercancel", this._onPointerUp);
      this.videoEl.removeEventListener("wheel", this._onWheel);
      this.videoEl.removeEventListener("contextmenu", this._onContextMenu);
      window.removeEventListener("keydown", this._onKeyDown, true);
      window.removeEventListener("keyup", this._onKeyUp, true);
      window.removeEventListener("blur", this._onBlur);
      document.removeEventListener("visibilitychange", this._onVisibility);
      document.removeEventListener("fullscreenchange", this._onFullscreenChange);
    }

    _buttonName(btnIndex) {
      if (btnIndex === 0) return "left";
      if (btnIndex === 1) return "middle";
      if (btnIndex === 2) return "right";
      return null;
    }

    _mapEvent(e) {
      const rect = this.videoEl.getBoundingClientRect();
      return mapClientPointToNormalized(
        e.clientX,
        e.clientY,
        rect,
        this.videoEl.videoWidth,
        this.videoEl.videoHeight
      );
    }

    _handlePointerDown(e) {
      if (!this.active) return;
      const mapped = this._mapEvent(e);
      if (!mapped || !mapped.inside) return;

      // First click after grant only acquires focus (prevents accidental clicks).
      if (!this.focused) {
        e.preventDefault();
        e.stopPropagation();
        this.focused = true;
        try {
          this.videoEl.focus();
        } catch (_err) {}
        this._setState("active", "已聚焦控制中");
        this.onToast("已进入控制焦点（Ctrl+Alt+End 或点击「结束控制」退出）");
        return;
      }

      const btn = this._buttonName(e.button);
      if (!btn) return;
      e.preventDefault();
      e.stopPropagation();
      this.heldButtons.add(btn);
      this.dragging = true;
      this._send({ type: "button", button: btn, down: true, u: mapped.clampedU, v: mapped.clampedV });
    }

    _flushMove() {
      if (!this.pendingMove || !this.active || !this.ws) return;
      if (this.ws.bufferedAmount > MAX_BUFFERED_MOVE_BYTES) {
        // Drop queued moves rather than building input lag.
        this.pendingMove = null;
        return;
      }
      const m = this.pendingMove;
      this.pendingMove = null;
      this._send({ type: "move", u: m.u, v: m.v });
    }

    _handlePointerMove(e) {
      if (!this.active || !this.focused) return;
      const mapped = this._mapEvent(e);
      if (!mapped) return;
      if (!mapped.inside && !this.dragging) return;
      this.pendingMove = { u: mapped.clampedU, v: mapped.clampedV };
      if (this.moveTimer == null) {
        this._flushMove();
        this.moveTimer = setTimeout(() => {
          this.moveTimer = null;
          this._flushMove();
        }, MOVE_INTERVAL_MS);
      }
    }

    _handlePointerUp(e) {
      if (!this.active || this.heldButtons.size === 0) return;
      const btn = this._buttonName(e.button);
      const mapped = this._mapEvent(e);
      const coords = mapped ? { u: mapped.clampedU, v: mapped.clampedV } : {};
      if (btn && this.heldButtons.has(btn)) {
        this.heldButtons.delete(btn);
        this._send({ type: "button", button: btn, down: false, ...coords });
      } else {
        for (const held of Array.from(this.heldButtons)) {
          this._send({ type: "button", button: held, down: false, ...coords });
        }
        this.heldButtons.clear();
      }
      if (this.heldButtons.size === 0) this.dragging = false;
    }

    _handleWheel(e) {
      if (!this.active || !this.focused) return;
      const mapped = this._mapEvent(e);
      if (!mapped || !mapped.inside) return;
      e.preventDefault();
      // Normalize browser deltaY/deltaX into Win32 wheel detents (120 per notch).
      const unitScale = e.deltaMode === 1 ? 40 : e.deltaMode === 2 ? 120 : 1;
      const dy = Math.round(-e.deltaY * unitScale);
      const dx = Math.round(e.deltaX * unitScale);
      if (dx || dy) {
        this._send({ type: "wheel", dx: Math.max(-1200, Math.min(1200, dx)), dy: Math.max(-1200, Math.min(1200, dy)) });
      }
    }

    _isTypingLocalInput(target) {
      if (!target) return false;
      const tag = (target.tagName || "").toUpperCase();
      return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || target.isContentEditable;
    }

    _handleKeyDown(e) {
      if (!this.active || !this.focused) return;
      if (this._isTypingLocalInput(e.target)) return;
      // Ignore IME composition keystrokes.
      if (e.isComposing || e.keyCode === 229) return;
      // Always honor local exit shortcut: Ctrl + Alt + End.
      if (e.ctrlKey && e.altKey && e.code === "End") {
        e.preventDefault();
        e.stopPropagation();
        this.stop("已通过 Ctrl+Alt+End 退出控制");
        return;
      }
      if (!e.code) return;
      e.preventDefault();
      e.stopPropagation();
      this._send({ type: "key", code: e.code, down: true });
    }

    _handleKeyUp(e) {
      if (!this.active || !this.focused) return;
      if (this._isTypingLocalInput(e.target)) return;
      if (e.isComposing || e.keyCode === 229) return;
      if (!e.code) return;
      e.preventDefault();
      e.stopPropagation();
      this._send({ type: "key", code: e.code, down: false });
    }

    sendHotkey(name) {
      if (!this.active) return;
      this._send({ type: "hotkey", name });
    }

    sendText(text) {
      if (!this.active || !text) return false;
      return this._send({ type: "text", text });
    }

    switchDisplay(displayIndex) {
      if (!this.active) return;
      this._send({ type: "switch_display", display_index: displayIndex });
    }

    start(token, wsUrl, displayIndex) {
      this.stop();
      const targetUrl = (wsUrl || defaultWsUrl()).trim();
      this.saveCredentials(token, targetUrl);
      this._setState("connecting", "正在连接控制通道…");

      let ws;
      try {
        ws = new WebSocket(targetUrl);
      } catch (err) {
        this._setState("off", `控制地址无效: ${err.message}`);
        this.onToast(`控制地址无效: ${err.message}`);
        return;
      }
      this.ws = ws;

      ws.onopen = () => {
        if (this.ws !== ws) return;
        this._send({ type: "auth", token, display_index: displayIndex || 0 });
      };

      ws.onmessage = (ev) => {
        if (this.ws !== ws) return;
        let msg;
        try {
          msg = JSON.parse(ev.data);
        } catch (_err) {
          return;
        }
        if (msg.type === "granted") {
          this.active = true;
          this.focused = false;
          this.leaseId = msg.lease_id;
          this.display = msg.display || null;
          this.displays = Array.isArray(msg.displays) ? msg.displays : [];
          this.allowText = msg.allow_text !== false;
          this._bindEvents();
          this._syncKeyboardLock();
          this.heartbeatSeq = 0;
          this.heartbeatTimer = setInterval(() => {
            this._send({ type: "heartbeat", seq: ++this.heartbeatSeq });
          }, 1000);
          this._setState("active", "已授权 · 点击画面聚焦");
          this.onToast("远程控制已开启：先点击画面获取焦点，再进行操作");
        } else if (msg.type === "denied") {
          const map = {
            invalid_token: "控制口令错误",
            locked_out: "失败次数过多，已锁定 60 秒",
            busy: "当前已有其他控制会话正在占用",
            display_not_allowed: "目标屏幕未被允许控制",
            auth_timeout: "认证超时",
          };
          const reasonText = map[msg.reason] || msg.reason || "被拒绝";
          this.onToast(`控制申请被拒绝：${reasonText}`);
          this.stop(reasonText);
        } else if (msg.type === "revoked") {
          const map = {
            heartbeat_timeout: "心跳超时，已自动释放控制",
            idle_timeout: "长时间无操作，已自动释放控制",
            lease_expired: "控制时长已到，已自动释放",
            topology_changed: "显示器布局发生变化，已释放控制",
            client_release: "已结束控制",
            server_shutdown: "远控服务已关闭",
          };
          const text = map[msg.reason] || `控制已撤销 (${msg.reason || ""})`;
          this.onToast(text);
          this._cleanup();
          this._setState("off", text);
        } else if (msg.type === "display_switched") {
          this.display = msg.display || this.display;
          this._setState("active", `已切换至屏幕 ${this.display ? this.display.index : ""}`);
        } else if (msg.type === "error") {
          this.onToast(`控制操作失败: ${msg.reason || "unknown"}`);
        }
      };

      ws.onerror = () => {
        if (this.ws !== ws) return;
        this.onToast("无法连接到控制服务（请确认 input_agent.py 与反向代理已启动）");
      };

      ws.onclose = () => {
        if (this.ws !== ws) return;
        const wasActive = this.active;
        this._cleanup();
        this._setState("off", wasActive ? "控制连接已断开" : "");
      };
    }

    _cleanup() {
      this._unbindEvents();
      if (this.heartbeatTimer != null) {
        clearInterval(this.heartbeatTimer);
        this.heartbeatTimer = null;
      }
      if (this.moveTimer != null) {
        clearTimeout(this.moveTimer);
        this.moveTimer = null;
      }
      this.pendingMove = null;
      this.heldButtons.clear();
      this.dragging = false;
      this.active = false;
      this.focused = false;
      this.leaseId = null;
      this._syncKeyboardLock();
      if (this.ws) {
        const old = this.ws;
        this.ws = null;
        try {
          old.onopen = null;
          old.onmessage = null;
          old.onerror = null;
          old.onclose = null;
          old.close();
        } catch (_err) {}
      }
    }

    stop(notice) {
      if (this.ws && this.ws.readyState === WebSocket.OPEN && this.active) {
        this._send({ type: "release" });
      }
      this._cleanup();
      this._setState("off", notice || "");
    }
  }

  return { mapClientPointToNormalized, RemoteControlClient };
});
