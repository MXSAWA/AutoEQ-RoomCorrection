"use strict";

// Run with node --test tests/mobile_audio.test.cjs. No device or network I/O.
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");
const path = require("node:path");
const source = name => fs.readFileSync(path.join(__dirname, "../room_eq/mobile_web", name), "utf8");

test("a missing block discards a take without affecting the next recording", () => {
  const messages = [];
  let Processor;
  class AudioWorkletProcessor {
    constructor() { this.port = {postMessage: m => messages.push(m)}; }
  }
  const ctx = {
    AudioWorkletProcessor, Float32Array, sampleRate: 44100, currentFrame: 0,
    registerProcessor: (_, cls) => { Processor = cls; }
  };
  vm.runInNewContext(source("recorder.js"), ctx);
  const processor = new Processor();
  const send = data => processor.port.onmessage({data});
  const block = off => Float32Array.from({length: 128}, (_, i) => (i + off) / 256);
  send({op: "start", id: 1, samples: new Float32Array(2048)});
  for (const step of [128, 128, 256, 128]) {
    ctx.currentFrame += step;
    processor.process([[block(1)]]);
  }
  send({op: "stop", id: 1});
  assert.deepEqual(messages.map(m => m.op), ["started", "gap"]);
  messages.length = 0;
  send({op: "start", id: 2, samples: new Float32Array(2048)});
  for (const data of [block(0), block(128)]) {
    ctx.currentFrame += 128;
    processor.process([[data]]);
  }
  send({op: "stop", id: 2});
  assert.deepEqual(messages.map(m => m.op), ["started", "pcm"]);
  assert.equal(messages[1].id, 2);
  assert.equal(messages[1].used, 256);
  assert.deepEqual(messages[1].samples.subarray(0, 256), Float32Array.from({length: 256}, (_, i) => i / 256));
});

function phone() {
  const settings = {deviceId: "private-id", sampleRate: 48000, channelCount: 1};
  const track = {
    label: "内置麦克风", muted: false, readyState: "live",
    stop() { this.readyState = "ended"; }, getSettings: () => settings
  };
  const stream = {getTracks: () => [track], getAudioTracks: () => [track]};
  const events = [];
  const media = new EventTarget();
  media.getUserMedia = async () => { events.push("permission"); return stream; };
  class AudioContext {
    constructor() {
      this.sampleRate = settings.sampleRate;
      this.audioWorklet = {addModule: async () => {}};
    }
    async resume() { events.push("resume"); this.state = "running"; }
    createMediaStreamSource() { return {connect: node => node}; }
    async close() { this.state = "closed"; }
  }
  class AudioWorkletNode {
    constructor() { this.port = {}; }
    connect() {}
    disconnect() {}
  }
  let timeout;
  const ctx = {window: {AudioContext}, navigator: {mediaDevices: media}, document: {hidden: false},
    AudioWorkletNode, setTimeout(fn) { timeout = fn; }, clearTimeout() { timeout = null; }};
  const Mic = vm.runInNewContext(source("microphone.js") + "\nPhoneMicrophone", ctx);
  const mic = new Mic(() => {}, reason => { events.push(reason); mic.stop(); });
  return {mic, events, media, track, settings, expire: () => timeout(), stream};
}

test("a permission dialog alone never makes the mic ready", async () => {
  const {mic, events, expire, track} = phone();
  let ready = false;
  const opening = mic.open().then(() => { ready = true; });
  assert.deepEqual(events, ["resume", "permission"]);
  await new Promise(setImmediate);
  assert.equal(ready, false);
  expire();
  await assert.rejects(opening, /noaudio/);
  mic.stop();
  assert.equal(track.readyState, "ended");
});

test("permission returning after disconnect immediately stops the stream", async () => {
  const {mic, track} = phone();
  const opening = mic.open();
  mic.stop();
  await assert.rejects(opening, /background/);
  assert.equal(track.readyState, "ended");
});

for (const event of ["input", "interrupted", "mute"]) {
  test("live capture stops on " + event, async () => {
    const {mic, media, track, settings, events} = phone();
    const opening = mic.open();
    await new Promise(setImmediate);
    mic.recorder.port.onmessage({data: {op: "peak", value: 0}});
    const info = await opening;
    assert.equal(info.rate, 48000);
    assert.ok(!JSON.stringify(info).includes("private-id"));
    media.dispatchEvent(new Event("devicechange"));
    assert.equal(track.readyState, "live");
    if (event === "input") {
      settings.deviceId = "another-input";
      media.dispatchEvent(new Event("devicechange"));
    } else if (event === "interrupted") {
      mic.engine.state = "interrupted";
      mic.engine.onstatechange();
    } else {
      track.muted = true;
      track.onmute();
    }
    assert.equal(events.at(-1), event === "input" ? "input" : "interrupted");
    assert.equal(track.readyState, "ended");
    assert.equal(mic.engine.state, "closed");
  });
}
