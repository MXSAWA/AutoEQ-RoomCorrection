"use strict";

// One attempt owns its stream. A late permission result must never reactivate
// capture after the user leaves, disconnects, or retries.
class PhoneMicrophone {
  constructor(onAudio, onInterrupt) {
    this.onAudio = onAudio;
    this.onInterrupt = onInterrupt;
    this.stopped = false;
    this.changed = () => this.check();
  }

  async open() {
    const Engine = window.AudioContext || window.webkitAudioContext;
    const engine = this.engine = new Engine();
    // Both calls must begin during the tap. Don't wait for permission before
    // resuming, and handle rejection even if the permission sheet stays open.
    const resumed = engine.resume().then(() => true, () => false);
    const stream = await navigator.mediaDevices.getUserMedia({audio: {
      channelCount: 1, sampleRate: {ideal: 48000},
      autoGainControl: false, noiseSuppression: false, echoCancellation: false
    }});
    if (this.stopped || document.hidden) {
      stream.getTracks().forEach(track => track.stop());
      throw new Error("background");
    }
    this.stream = stream;
    const track = this.track = stream.getAudioTracks()[0];
    if (!track || track.readyState !== "live") throw new Error("noaudio");

    // Start the short timeout only after the user has answered iOS's prompt.
    let timer;
    try {
      await Promise.race([
        this.connect(resumed),
        new Promise((_, reject) => {
          timer = setTimeout(() => reject(new Error("noaudio")), 5500);
        })
      ]);
    } finally {
      clearTimeout(timer);
    }
    if (!this.check()) throw new Error("noaudio");
    const settings = track.getSettings();
    const stateOf = key => settings[key] === false ? "已关" : settings[key] === true ? "开启" : "未知";
    const device = Array.from(track.label.replace(/[\p{C}\p{Z}]/gu, " ").trim()).slice(0, 100).join("") || "手机麦克风";
    const processing = ["自动增益" + stateOf("autoGainControl"), "降噪" + stateOf("noiseSuppression"),
                        "回声消除" + stateOf("echoCancellation")].join(" · ");
    return {rate: engine.sampleRate, device, processing};
  }

  async connect(resumed) {
    const {engine, track} = this;
    if (!await resumed || this.stopped) throw new Error("noaudio");
    if (![44100, 48000].includes(engine.sampleRate)) throw new Error("rate");
    await engine.audioWorklet.addModule("/recorder.js");
    if (this.stopped) throw new Error("noaudio");
    const recorder = this.recorder = new AudioWorkletNode(engine, "phone-recorder", {
      channelCount: 1, channelCountMode: "explicit", outputChannelCount: [1]
    });
    const firstBlock = new Promise((resolve, reject) => {
      this.abortStartup = () => reject(new Error("noaudio"));
      recorder.port.onmessage = event => {
        if (this.stopped) return;
        if (event.data.op === "peak" && Number.isFinite(event.data.value)) resolve();
        this.onAudio(event);
      };
    });
    recorder.onprocessorerror = this.abortStartup;
    this.source = engine.createMediaStreamSource(this.stream);
    this.source.connect(recorder).connect(engine.destination);
    await firstBlock;
    if (this.stopped) throw new Error("noaudio");
    this.abortStartup = null;
    this.input = this.signature();
    recorder.onprocessorerror = track.onended = track.onmute = () => this.interrupt("interrupted");
    engine.onstatechange = this.changed;
    navigator.mediaDevices.addEventListener?.("devicechange", this.changed);
  }

  signature() {
    // Stay on the same input for the full set of measurements. Hardware IDs
    // remain in memory on the phone. An unrelated devicechange is harmless.
    const s = this.track.getSettings();
    return JSON.stringify([this.engine.sampleRate, s.sampleRate, this.track.label, s.deviceId,
      s.groupId, s.channelCount, s.autoGainControl, s.noiseSuppression, s.echoCancellation]);
  }

  check() {
    if (this.stopped) return false;
    if (document.hidden) return this.interrupt("background");
    if (this.track.muted || this.track.readyState !== "live" || this.engine.state !== "running")
      return this.interrupt("interrupted");
    if (this.input !== this.signature()) return this.interrupt("input");
    return true;
  }

  interrupt(reason) {
    if (!this.stopped) this.onInterrupt(reason);
    return false;
  }

  stop() {
    if (this.stopped) return;
    this.stopped = true;
    this.abortStartup?.();
    navigator.mediaDevices.removeEventListener?.("devicechange", this.changed);
    if (this.track) this.track.onended = this.track.onmute = null;
    if (this.recorder) {
      this.recorder.port.onmessage = this.recorder.onprocessorerror = null;
      this.recorder.disconnect();
    }
    this.stream?.getTracks().forEach(track => track.stop());
    if (this.engine) {
      this.engine.onstatechange = null;
      this.engine.close().catch(() => {});
    }
  }
}
