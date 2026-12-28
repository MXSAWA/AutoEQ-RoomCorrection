"""Offline phone browser smoke test. Requires Playwright, its WebKit build and/or Edge.

    python -m playwright install webkit
    python tools/mobile_browser_test.py --browser both --screenshots work/mobile-smoke

The only server is a loopback MobileServer. No real microphone, speaker, EQ
configuration, phone pairing code or system trust setting is used.
"""
from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import ssl
import sys
import threading
import time
from unittest.mock import patch
from urllib.parse import urlsplit

import numpy as np
from cryptography import x509
from cryptography.hazmat.primitives import serialization
from playwright.sync_api import sync_playwright

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from room_eq.mobile_server import MobileServer
from room_eq.mobile_tls import create_context


# Playwright's Windows WebKit build omits Web Audio and MediaDevices. Exercise
# the actual app and recorder code with a synthetic track and a simulated clock.
# This models browser events, not Safari hardware capture or iOS permission UI.
WEBKIT_AUDIO = r"""
(() => {
  const sampleRate = 44100;
  const channel = new MessageChannel();
  let currentFrame = 0, Processor, tried = false;
  class AudioWorkletProcessor {
    constructor() { this.port = channel.port1; }
  }
  function registerProcessor(name, cls) { Processor = cls; }
  /* RECORDER */
  const track = Object.assign(new EventTarget(), {
    label: "iPhone 麦克风", muted: false, readyState: "live", enabled: true,
    stop() { this.readyState = "ended"; },
    getSettings: () => ({deviceId: "synthetic", sampleRate, channelCount: 1})
  });
  const stream = {getAudioTracks: () => [track], getTracks: () => [track]};
  Object.defineProperty(navigator, "mediaDevices", {
    value: Object.assign(new EventTarget(), {getUserMedia: async () => {
      if (!tried) {
        tried = true;
        await new Promise(resolve => setTimeout(resolve, 150));
        throw new DOMException("Synthetic refusal", "NotAllowedError");
      }
      return stream;
    }})
  });
  window.AudioContext = class {
    constructor() {
      this.sampleRate = sampleRate;
      this.state = "suspended";
      this.audioWorklet = {addModule: async path => {
        const response = await fetch(path);
        if (!response.ok) throw Error("Missing recorder module");
      }};
    }
    async resume() { this.state = "running"; }
    async close() { this.state = "closed"; }
    createMediaStreamSource() { return {connect: node => node, disconnect() {}}; }
  };
  window.AudioWorkletNode = class {
    constructor() {
      this.processor = new Processor();
      this.port = channel.port2;
    }
    connect() {
      const block = Float32Array.from({length: 128}, (_, i) => .05 * Math.sin(i * Math.PI / 16));
      const start = performance.now();
      this.timer = setInterval(() => {
        const end = (performance.now() - start) * sampleRate / 1000;
        while (currentFrame < end) {
          this.processor.process([[block]]);
          currentFrame += block.length;
        }
      }, 20);
    }
    disconnect() { clearInterval(this.timer); }
  };
})();
"""


def edge_args(port):
    # Pin the ephemeral test certificate only in this throwaway browser process.
    pem = ssl.get_server_certificate(("127.0.0.1", port), timeout=3).encode()
    public = x509.load_pem_x509_certificate(pem).public_key()
    der = public.public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
    pin = base64.b64encode(hashlib.sha256(der).digest()).decode()
    return ["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream",
            "--ignore-certificate-errors-spki-list=" + pin, "--mute-audio", "--no-proxy-server"]


def wait(page, predicate, description, timeout=8):
    end = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() >= end:
            raise AssertionError("Timed out waiting for " + description)
        page.wait_for_timeout(40)


def exercise(page, url, server, actions, screenshot, webkit):
    errors = []
    page.on("pageerror", lambda exc: errors.append(str(exc)))
    page.set_default_timeout(8000)
    page.goto(url)
    page.locator("#enable").wait_for()
    assert page.locator("#pair-number").inner_text() == server.pair_number
    assert not page.evaluate("location.hash")
    screenshot("welcome")
    main = page.locator('[data-action="main"]')
    page.locator("#enable").tap()
    if webkit:
        page.locator("#permission-error").wait_for()
        wait(page, lambda: server.permission == "denied", "permission refusal")
        assert server.paired and not server.info and not actions
        screenshot("permission-error")
        page.locator("#enable").tap()
    wait(page, lambda: server.info, "microphone readiness")
    page.locator("#approve").wait_for()
    assert not actions and not page.locator("#authorized").is_visible()
    screenshot("approval")
    rate = server.info["rate"]
    assert rate in (44100, 48000)
    state = dict(status="手机已连接。请保持页面亮屏并将手机放在主听位。", output="桌面音箱",
                 actions=["main", "level"], approved=True, points=0, progress=0, curve=None)
    server.update(state)
    page.locator("#console").wait_for()
    page.locator("#pair-check").wait_for(state="hidden")
    main.wait_for()
    screenshot("measure")
    main.tap()
    page.locator("#proceed").tap()
    page.locator("#countdown").wait_for()
    page.locator("#back").tap()
    main.tap()
    assert actions == []
    start = time.monotonic()
    page.locator("#proceed").tap()
    wait(page, lambda: actions, "main action")
    assert actions == ["main"] and time.monotonic() - start >= 2.9

    with ThreadPoolExecutor(1) as pool:
        for channel in ("左声道", "右声道"):
            server.update(dict(state, measuring=True, point="主听位", channel=channel, actions=["cancel"]))
            # Stand in for the desktop's playback without opening an audio output.
            take = pool.submit(server.capture, 1, lambda: time.sleep(1), threading.Event())
            wait(page, lambda: channel in page.locator("#current-step").inner_text(), channel)
            if channel == "左声道":
                screenshot("capture")
            wait(page, take.done, channel + " PCM", timeout=12)
            pcm = take.result()
            assert len(pcm) >= rate * .9 and np.isfinite(pcm).all() and np.max(np.abs(pcm)) > 0

    hz = np.geomspace(20, 20000, 200)
    target = np.linspace(4, -2, len(hz))
    raw = target + 3 * np.sin(np.log(hz) * 6)
    curve = dict(hz=hz.tolist(), raw=raw.tolist(), target=target.tolist(),
                 eq=(.3 * raw + .7 * target).tolist(), verified=[])
    state.update(status="主听位测量完成。", curve=curve, points=1, actions=["tune", "left", "main", "level"])
    server.update(state)
    page.locator('[data-action="left"]').wait_for()
    screenshot("left")
    page.locator("#tab-results").tap()
    page.locator("#plot").wait_for()
    page.locator("#chart").tap()
    wait(page, lambda: "Hz" in page.locator("#legend").inner_text(), "frequency cursor")
    screenshot("results")
    page.locator("#tab-measure").tap()
    state.update(points=2, actions=["right", "main", "tune", "level"])
    server.update(state)
    page.locator('[data-action="right"]').wait_for()
    assert page.locator("#phone").get_attribute("transform") == "translate(246 80)"
    state.update(points=3, actions=["main", "tune", "level"])
    server.update(state)
    page.locator("#room").wait_for(state="hidden")
    assert page.locator("#to-results").is_enabled()
    if webkit:
        # Change just the synthetic track while idle. No new take or approval
        # should survive switching from the original microphone.
        page.evaluate("""async () => {
          const [input] = (await navigator.mediaDevices.getUserMedia()).getTracks();
          input.label = "Other microphone";
          navigator.mediaDevices.dispatchEvent(new Event("devicechange"));
        }""")
        wait(page, lambda: "输入已变化" in server.reason, "input change")
    else:
        page.locator("#disconnect").tap()
    wait(page, lambda: server.expired, "disconnect")
    assert not errors, errors
    return rate


def run(pw, name, screenshots):
    with patch.dict(os.environ, AUTOEQ_TLS_CERT="", AUTOEQ_TLS_KEY=""):
        tls, fingerprint = create_context("127.0.0.1")
    actions = []
    server = MobileServer("127.0.0.1", tls, actions.append)
    url = server.start() + "." + fingerprint.replace(":", "")
    origin = "https://" + urlsplit(url).netloc
    server.update(dict(output="桌面音箱", actions=[], approved=False, points=0))
    try:
        webkit = name == "webkit"
        browser = (pw.webkit.launch(headless=True) if webkit else
                   pw.chromium.launch(channel="msedge", headless=True, args=edge_args(server.port)))
        try:
            # WebKit's certificate exception stays inside a disposable context.
            # No page in it may fetch anything outside this one loopback port.
            context = browser.new_context(**pw.devices["iPhone 13"], ignore_https_errors=webkit,
                                          service_workers="block")
            context.route("**/*", lambda r: r.continue_() if r.request.url.startswith(origin + "/") else r.abort())
            if webkit:
                recorder = (ROOT / "room_eq/mobile_web/recorder.js").read_text(encoding="utf-8")
                context.add_init_script(script=WEBKIT_AUDIO.replace("/* RECORDER */", recorder))
            page = context.new_page()

            def screenshot(label):
                if screenshots:
                    page.screenshot(path=screenshots / f"{name}-{label}.png", full_page=True, scale="css")
                if label in ("welcome", "permission-error", "measure", "results"):
                    original = page.viewport_size
                    for width in (320, 375, 390, 430):
                        page.set_viewport_size({"width": width, "height": 800})
                        assert page.evaluate("document.documentElement.scrollWidth <= innerWidth"), (label, width)
                    page.set_viewport_size(original)

            rate = exercise(page, url, server, actions, screenshot, webkit)
            source = "simulated Web Audio" if webkit else "fake mic, real AudioWorklet"
            print(f"PASS {name} ({source}), {rate} Hz, two takes")
        finally:
            browser.close()
    finally:
        server.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--browser", choices=("edge", "webkit", "both"), default="both")
    parser.add_argument("--screenshots", type=Path)
    args = parser.parse_args()
    with sync_playwright() as playwright:
        for engine in (("webkit", "edge") if args.browser == "both" else (args.browser,)):
            run(playwright, engine, args.screenshots)
