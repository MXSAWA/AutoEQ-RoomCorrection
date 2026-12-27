"use strict";

// Only the peak meter crosses the port while idle. The main thread supplies a
// preallocated, bounded buffer for each take, then receives ownership back.
class PhoneRecorder extends AudioWorkletProcessor {
  constructor() {
    super();
    this.take = null;
    this.peak = 0;
    this.frames = 0;
    this.port.onmessage = ({data}) => {
      if (data.op === "start") {
        this.take = {id: data.id, samples: data.samples, used: 0};
      } else if (this.take && this.take.id === data.id) {
        const take = this.take;
        this.take = null;
        if (data.op === "stop") {
          this.port.postMessage({op: "pcm", ...take}, [take.samples.buffer]);
        }
      }
    };
  }

  process(inputs) {
    const input = inputs[0][0];
    const take = this.take;
    if (take) {
      if (!input || take.used + input.length > take.samples.length ||
          (take.used && currentFrame !== take.nextFrame)) {
        this.port.postMessage({op: "gap", id: take.id});
        this.take = null;
      } else {
        take.samples.set(input, take.used);
        if (!take.used) this.port.postMessage({op: "started", id: take.id});
        take.used += input.length;
        take.nextFrame = currentFrame + input.length;
      }
    }
    if (input) {
      for (let i = 0; i < input.length; i++) this.peak = Math.max(this.peak, Math.abs(input[i]));
      this.frames += input.length;
      if (this.frames >= sampleRate / 10) {
        this.port.postMessage({op: "peak", value: this.peak});
        this.frames = 0;
        this.peak = 0;
      }
    }
    // Intentionally leave output silent so the microphone never feeds back.
    return true;
  }
}

registerProcessor("phone-recorder", PhoneRecorder);
