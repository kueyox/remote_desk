(function (root, factory) {
  "use strict";
  const api = factory();
  if (typeof module === "object" && module.exports) {
    module.exports = api;
  } else {
    root.RtcSession = api.RtcSession;
    root.extractStatsFromReport = api.extractStatsFromReport;
  }
})(typeof globalThis !== "undefined" ? globalThis : this, function () {
  "use strict";

  function extractStatsFromReport(stats) {
    let width = 0;
    let height = 0;
    let fps = 0;
    let bytes = 0;
    let ts = 0;
    let selectedPairId = null;
    const candidatePairs = new Map();

    if (stats && typeof stats.forEach === "function") {
      stats.forEach((r) => {
        if (!r || !r.type) return;
        if (r.type === "inbound-rtp" && r.kind === "video") {
          width = r.frameWidth || width;
          height = r.frameHeight || height;
          fps = Math.round(r.framesPerSecond || 0);
          bytes = r.bytesReceived || 0;
          ts = r.timestamp || 0;
        } else if (r.type === "transport" && r.selectedCandidatePairId) {
          selectedPairId = r.selectedCandidatePairId;
        } else if (r.type === "candidate-pair") {
          candidatePairs.set(r.id, r);
        }
      });
    }

    let rttMs = null;
    if (selectedPairId && candidatePairs.has(selectedPairId)) {
      const p = candidatePairs.get(selectedPairId);
      if (p && p.currentRoundTripTime != null) {
        rttMs = Math.round(p.currentRoundTripTime * 1000);
      }
    } else {
      for (const p of candidatePairs.values()) {
        if (p && p.nominated && p.state === "succeeded" && p.currentRoundTripTime != null) {
          rttMs = Math.round(p.currentRoundTripTime * 1000);
          break;
        }
      }
    }

    return { width, height, fps, bytes, ts, rttMs };
  }

  class RtcSession {
    constructor(options) {
      this.streamName = options.streamName;
      this.video = Boolean(options.video);
      this.audio = Boolean(options.audio);
      this.iceWaitMs = options.iceWaitMs != null ? options.iceWaitMs : 800;
      this.sdpTimeoutMs = options.sdpTimeoutMs != null ? options.sdpTimeoutMs : 10000;
      this.reconnectDelays = Array.isArray(options.reconnectDelays)
        ? options.reconnectDelays
        : [2, 4, 8, 12, 15];
      this.statsIntervalMs = options.statsIntervalMs != null ? options.statsIntervalMs : 1500;

      this.onState = typeof options.onState === "function" ? options.onState : () => {};
      this.onTrack = typeof options.onTrack === "function" ? options.onTrack : () => {};
      this.onStats = typeof options.onStats === "function" ? options.onStats : () => {};

      this._createPc =
        options.createPeerConnection || ((cfg) => new RTCPeerConnection(cfg));
      this._createStream =
        options.createMediaStream || (() => new MediaStream());
      this._fetch = options.fetchImpl || ((url, init) => fetch(url, init));
      this._setTimeout = options.setTimeoutImpl || ((fn, ms) => setTimeout(fn, ms));
      this._clearTimeout = options.clearTimeoutImpl || ((id) => clearTimeout(id));
      this._setInterval = options.setIntervalImpl || ((fn, ms) => setInterval(fn, ms));
      this._clearInterval = options.clearIntervalImpl || ((id) => clearInterval(id));
      this._AbortController =
        options.AbortControllerImpl ||
        (typeof AbortController !== "undefined" ? AbortController : null);

      this.pc = null;
      this.stream = null;
      this.sessionId = 0;
      this.abortCtrl = null;
      this.reconnectTimer = null;
      this.statsTimer = null;
      this.retryCount = 0;
      this.wantConnected = false;
      this.active = false;
      this.connected = false;
      this.prevBytes = 0;
      this.prevTs = 0;
    }

    _clearReconnect() {
      if (this.reconnectTimer != null) {
        this._clearTimeout(this.reconnectTimer);
        this.reconnectTimer = null;
      }
    }

    _stopStats() {
      if (this.statsTimer != null) {
        this._clearInterval(this.statsTimer);
        this.statsTimer = null;
      }
      this.prevBytes = 0;
      this.prevTs = 0;
      this.onStats({ width: 0, height: 0, fps: 0, kbps: 0, rttMs: null });
    }

    _startStats(myId, pc) {
      this._stopStats();
      if (!this.video) return;
      this.statsTimer = this._setInterval(async () => {
        if (myId !== this.sessionId || this.pc !== pc) return;
        try {
          const stats = await pc.getStats();
          if (myId !== this.sessionId || this.pc !== pc) return;
          const info = extractStatsFromReport(stats);
          let kbps = 0;
          if (this.prevTs > 0 && info.ts > this.prevTs && info.bytes >= this.prevBytes) {
            kbps = Math.round(((info.bytes - this.prevBytes) * 8) / (info.ts - this.prevTs));
          }
          this.prevBytes = info.bytes;
          this.prevTs = info.ts;
          this.onStats({
            width: info.width,
            height: info.height,
            fps: info.fps,
            kbps,
            rttMs: info.rttMs,
          });
        } catch (_err) {
          // Ignore transient stats errors while closing.
        }
      }, this.statsIntervalMs);
    }

    _waitIceGathering(pc, myId) {
      return new Promise((resolve) => {
        if (pc.iceGatheringState === "complete" || myId !== this.sessionId) {
          resolve();
          return;
        }
        let done = false;
        const finish = () => {
          if (done) return;
          done = true;
          this._clearTimeout(timer);
          if (typeof pc.removeEventListener === "function") {
            pc.removeEventListener("icegatheringstatechange", onState);
          }
          resolve();
        };
        const onState = () => {
          if (pc.iceGatheringState === "complete" || myId !== this.sessionId) {
            finish();
          }
        };
        const timer = this._setTimeout(finish, this.iceWaitMs);
        if (typeof pc.addEventListener === "function") {
          pc.addEventListener("icegatheringstatechange", onState);
        }
      });
    }

    _abortInFlight() {
      if (this.abortCtrl) {
        try {
          this.abortCtrl.abort();
        } catch (_err) {}
        this.abortCtrl = null;
      }
    }

    _closePc() {
      this.active = false;
      this.connected = false;
      this._stopStats();
      this._abortInFlight();
      if (this.stream && typeof this.stream.getTracks === "function") {
        this.stream.getTracks().forEach((track) => {
          try {
            track.stop();
          } catch (_err) {}
        });
      }
      if (this.pc) {
        const old = this.pc;
        this.pc = null;
        try {
          if (typeof old.getReceivers === "function") {
            old.getReceivers().forEach((receiver) => {
              if (receiver && receiver.track && typeof receiver.track.stop === "function") {
                try {
                  receiver.track.stop();
                } catch (_err) {}
              }
            });
          }
          old.onconnectionstatechange = null;
          old.ontrack = null;
          old.close();
        } catch (_err) {}
      }
      this.stream = null;
    }

    scheduleReconnect(reason, myId) {
      if (myId != null && myId !== this.sessionId) return;
      if (!this.wantConnected) return;
      // Deduplicate retries within a single disconnect episode (e.g. disconnected -> failed).
      if (this.reconnectTimer != null) return;
      if (this.retryCount >= this.reconnectDelays.length) {
        this.connected = false;
        this.onState({
          kind: "error",
          reason,
          exhausted: true,
          retryCount: this.retryCount,
          maxRetries: this.reconnectDelays.length,
        });
        return;
      }
      const delaySec = this.reconnectDelays[this.retryCount++];
      const scheduledSession = this.sessionId;
      this.connected = false;
      this.onState({
        kind: "reconnecting",
        reason,
        delaySec,
        retryCount: this.retryCount,
        maxRetries: this.reconnectDelays.length,
      });
      this.reconnectTimer = this._setTimeout(() => {
        this.reconnectTimer = null;
        if (this.wantConnected && this.sessionId === scheduledSession) {
          this.connect(true);
        }
      }, delaySec * 1000);
    }

    async switchStream(newName) {
      if (this.streamName === newName) return;
      this.streamName = newName;
      if (this.wantConnected || this.active) {
        await this.connect(false);
      }
    }

    async connect(isRetry = false) {
      this._clearReconnect();
      const myId = ++this.sessionId;
      if (!isRetry) this.retryCount = 0;
      this.wantConnected = true;
      this._closePc();
      this.active = true;

      const targetStream = this.streamName;
      this.onState({ kind: "connecting", streamName: targetStream, isRetry });

      const pc = this._createPc({ iceServers: [] });
      this.pc = pc;
      if (this.video) pc.addTransceiver("video", { direction: "recvonly" });
      if (this.audio) pc.addTransceiver("audio", { direction: "recvonly" });

      const stream = this._createStream();
      this.stream = stream;

      pc.ontrack = (ev) => {
        if (myId !== this.sessionId || this.pc !== pc) return;
        if (ev.track && stream.getTracks && !stream.getTracks().includes(ev.track)) {
          stream.addTrack(ev.track);
        }
        this.onTrack(ev.track, stream);
      };

      pc.onconnectionstatechange = () => {
        if (myId !== this.sessionId || this.pc !== pc) return;
        const st = pc.connectionState;
        if (st === "connected") {
          this.retryCount = 0;
          this.connected = true;
          this._clearReconnect();
          this.onState({ kind: "connected", streamName: targetStream });
        } else if (st === "failed" || st === "disconnected") {
          this.scheduleReconnect(`WebRTC 状态: ${st}`, myId);
        }
      };

      let sdpTimer = null;
      try {
        const offer = await pc.createOffer();
        if (myId !== this.sessionId || !this.wantConnected) return;
        await pc.setLocalDescription(offer);
        if (myId !== this.sessionId || !this.wantConnected) return;

        await this._waitIceGathering(pc, myId);
        // Critical check: do NOT issue POST if disconnected/switched during ICE gathering.
        if (myId !== this.sessionId || !this.wantConnected || this.pc !== pc) return;

        const ctrl = this._AbortController ? new this._AbortController() : null;
        this.abortCtrl = ctrl;
        if (ctrl) {
          sdpTimer = this._setTimeout(() => {
            try {
              ctrl.abort();
            } catch (_err) {}
          }, this.sdpTimeoutMs);
        }

        const resp = await this._fetch(
          `/api/webrtc?src=${encodeURIComponent(targetStream)}`,
          {
            method: "POST",
            headers: { "Content-Type": "application/sdp" },
            body: pc.localDescription ? pc.localDescription.sdp : "",
            signal: ctrl ? ctrl.signal : undefined,
          }
        );

        if (sdpTimer != null) {
          this._clearTimeout(sdpTimer);
          sdpTimer = null;
        }
        if (this.abortCtrl === ctrl) this.abortCtrl = null;
        if (myId !== this.sessionId || !this.wantConnected || this.pc !== pc) return;

        if (!resp.ok) {
          const errText = await resp.text();
          throw new Error(errText || `HTTP ${resp.status}`);
        }
        const answerSdp = await resp.text();
        if (myId !== this.sessionId || !this.wantConnected || this.pc !== pc) return;

        await pc.setRemoteDescription({ type: "answer", sdp: answerSdp });
        if (myId !== this.sessionId || !this.wantConnected || this.pc !== pc) return;

        this._startStats(myId, pc);
      } catch (err) {
        if (sdpTimer != null) {
          this._clearTimeout(sdpTimer);
          sdpTimer = null;
        }
        if (myId !== this.sessionId) return;
        this._closePc();
        const reason = err && err.name === "AbortError"
          ? "信令请求超时"
          : (err && err.message) || String(err);
        if (this.wantConnected && isRetry) {
          this.scheduleReconnect(reason, myId);
        } else if (this.wantConnected) {
          this.wantConnected = false;
          this.onState({ kind: "error", reason, exhausted: false });
        }
      }
    }

    disconnect() {
      this.sessionId++;
      this.wantConnected = false;
      this.retryCount = 0;
      this._clearReconnect();
      this._closePc();
      this.onState({ kind: "idle", streamName: this.streamName });
    }
  }

  return { RtcSession, extractStatsFromReport };
});
