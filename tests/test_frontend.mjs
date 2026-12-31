import assert from "node:assert/strict";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { RtcSession, extractStatsFromReport } = require("../www/rtc-session.js");
const { mapClientPointToNormalized } = require("../www/control.js");

function makeFakePcFactory() {
  const pcs = [];
  const factory = () => {
    const listeners = new Map();
    const pc = {
      iceGatheringState: "gathering",
      connectionState: "new",
      localDescription: { sdp: "v=0-offer" },
      closed: false,
      addTransceiver() {},
      async createOffer() {
        return { type: "offer", sdp: "v=0-offer" };
      },
      async setLocalDescription(d) {
        this.localDescription = d;
      },
      async setRemoteDescription() {},
      addEventListener(name, fn) {
        if (!listeners.has(name)) listeners.set(name, new Set());
        listeners.get(name).add(fn);
      },
      removeEventListener(name, fn) {
        listeners.get(name)?.delete(fn);
      },
      emit(name) {
        listeners.get(name)?.forEach((fn) => fn());
      },
      close() {
        this.closed = true;
      },
    };
    pcs.push(pc);
    return pc;
  };
  return { pcs, factory };
}

function makeFakeTimers() {
  let nextId = 1;
  const timers = new Map();
  return {
    setTimeoutImpl(fn, ms) {
      const id = nextId++;
      timers.set(id, { fn, ms });
      return id;
    },
    clearTimeoutImpl(id) {
      timers.delete(id);
    },
    setIntervalImpl() {
      return nextId++;
    },
    clearIntervalImpl() {},
    fireAll() {
      const copy = Array.from(timers.entries());
      timers.clear();
      for (const [, t] of copy) t.fn();
    },
    count() {
      return timers.size;
    },
  };
}

// 1. Disconnect during ICE gathering sends ZERO fetch POST requests
{
  const { pcs, factory } = makeFakePcFactory();
  const timers = makeFakeTimers();
  let fetchCalls = 0;
  const session = new RtcSession({
    streamName: "desktop",
    video: true,
    audio: true,
    createPeerConnection: factory,
    createMediaStream: () => ({ getTracks: () => [], addTrack() {} }),
    fetchImpl: async () => {
      fetchCalls++;
      return { ok: true, text: async () => "v=0-answer" };
    },
    ...timers,
  });

  const p = session.connect(false);
  await Promise.resolve();
  await Promise.resolve();
  session.disconnect();
  timers.fireAll();
  await p;
  assert.equal(fetchCalls, 0, "Expected 0 POSTs after disconnect during ICE gathering");
  assert.equal(pcs[0].closed, true);
}

// 2. Rapid switchStream cancels old request and only latest stream POSTs
{
  const { factory } = makeFakePcFactory();
  const timers = makeFakeTimers();
  const postedUrls = [];
  const session = new RtcSession({
    streamName: "desktop",
    video: true,
    audio: true,
    createPeerConnection: factory,
    createMediaStream: () => ({ getTracks: () => [], addTrack() {} }),
    fetchImpl: async (url) => {
      postedUrls.push(url);
      return { ok: true, text: async () => "v=0-answer" };
    },
    ...timers,
  });

  const p1 = session.connect(false);
  await Promise.resolve();
  const p2 = session.switchStream("desktop_low");
  await Promise.resolve();
  await Promise.resolve();
  timers.fireAll();
  await Promise.all([p1, p2]);
  assert.deepEqual(postedUrls, ["/api/webrtc?src=desktop_low"]);
}

// 3. disconnected -> failed within one episode only consumes 1 retry budget
{
  const { pcs, factory } = makeFakePcFactory();
  const timers = makeFakeTimers();
  const states = [];
  const session = new RtcSession({
    streamName: "desktop",
    video: true,
    audio: true,
    createPeerConnection: factory,
    createMediaStream: () => ({ getTracks: () => [], addTrack() {} }),
    fetchImpl: async () => ({ ok: true, text: async () => "v=0-answer" }),
    onState: (s) => states.push(s),
    ...timers,
  });

  const p = session.connect(false);
  await Promise.resolve();
  await Promise.resolve();
  timers.fireAll();
  await p;

  pcs[0].connectionState = "disconnected";
  pcs[0].onconnectionstatechange();
  pcs[0].connectionState = "failed";
  pcs[0].onconnectionstatechange();

  const reconnEvents = states.filter((s) => s.kind === "reconnecting");
  assert.equal(reconnEvents.length, 1, "disconnected->failed must schedule only 1 retry");
  assert.equal(reconnEvents[0].retryCount, 1);
}

// 4. selectedCandidatePairId RTT extraction ignores unrelated succeeded pairs
{
  const stats = new Map([
    ["t1", { type: "transport", selectedCandidatePairId: "pair-selected" }],
    ["pair-selected", { id: "pair-selected", type: "candidate-pair", state: "succeeded", currentRoundTripTime: 0.018 }],
    ["pair-other", { id: "pair-other", type: "candidate-pair", state: "succeeded", currentRoundTripTime: 0.999 }],
    ["v1", { type: "inbound-rtp", kind: "video", frameWidth: 2560, frameHeight: 1440, framesPerSecond: 30, bytesReceived: 12000, timestamp: 1000 }],
  ]);
  const info = extractStatsFromReport(stats);
  assert.equal(info.rttMs, 18);
  assert.equal(info.width, 2560);
  assert.equal(info.height, 1440);
}

// 5. mapClientPointToNormalized handles 16:9 letterbox in 1000x800 CSS rect
{
  const rect = { left: 0, top: 0, width: 1000, height: 800 };
  const topBar = mapClientPointToNormalized(500, 50, rect, 1920, 1080);
  assert.equal(topBar.inside, false, "Top letterbox must be outside");

  const center = mapClientPointToNormalized(500, 400, rect, 1920, 1080);
  assert.equal(center.inside, true);
  assert.ok(Math.abs(center.u - 0.5) < 1e-6);
  assert.ok(Math.abs(center.v - 0.5) < 1e-6);

  const bottomRight = mapClientPointToNormalized(1000, 118.75 + 562.5, rect, 1920, 1080);
  assert.equal(bottomRight.inside, true);
  assert.ok(Math.abs(bottomRight.u - 1.0) < 1e-6);
  assert.ok(Math.abs(bottomRight.v - 1.0) < 1e-6);
}

// 6. RtcSession.disconnect() stops both stream tracks and pc.getReceivers() tracks
{
  let streamTrackStopped = 0;
  let receiverTrackStopped = 0;
  const fakeStreamTrack = { stop() { streamTrackStopped++; } };
  const fakeReceiverTrack = { stop() { receiverTrackStopped++; } };
  const timers = makeFakeTimers();
  const session = new RtcSession({
    streamName: "desktop",
    video: true,
    audio: false,
    createPeerConnection: () => ({
      iceGatheringState: "complete",
      connectionState: "connected",
      localDescription: { sdp: "v=0-offer" },
      addTransceiver() {},
      async createOffer() { return { type: "offer", sdp: "v=0-offer" }; },
      async setLocalDescription(d) { this.localDescription = d; },
      async setRemoteDescription() {},
      getReceivers() { return [{ track: fakeReceiverTrack }]; },
      close() {},
    }),
    createMediaStream: () => ({
      getTracks: () => [fakeStreamTrack],
      addTrack() {},
    }),
    fetchImpl: async () => ({ ok: true, text: async () => "v=0-answer" }),
    ...timers,
  });

  await session.connect(false);
  session.disconnect();
  assert.equal(streamTrackStopped, 1, "Expected stream track to be stopped on disconnect");
  assert.equal(receiverTrackStopped, 1, "Expected receiver track to be stopped on disconnect");
}

console.log("ALL_FRONTEND_TESTS_PASSED");
