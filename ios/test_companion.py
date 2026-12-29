"""Run hosted XCTest against the real desktop server with no sound hardware.

From the repository root on macOS: python3 -m ios.test_companion
The fixture is a test-bundle resource only. Never expose the listener to the LAN.
"""

from concurrent.futures import ThreadPoolExecutor
import argparse
import json
from pathlib import Path
from queue import Queue
import subprocess
import threading
import time

import numpy as np

from room_eq.mobile_server import MobileServer
from room_eq.mobile_tls import create_context


def exercise(server: MobileServer, actions: Queue, stopping: threading.Event):
    while not server.info:
        if stopping.wait(.04):
            raise RuntimeError("The simulator did not reach microphone readiness.")
        if server.expired:
            raise RuntimeError("Simulator pairing expired.")
    if server.info != {"device": "Simulator", "processing": "Test", "rate": 48000}:
        raise ValueError("Unexpected simulator audio format.")
    server.update({"approved": True, "output": "Test speakers", "actions": ["main"], "points": 0})
    if actions.get(timeout=10) != "main":
        raise ValueError("Unexpected action from the simulator.")
    for channel, expected in (("左声道", .125), ("右声道", -.25)):
        server.update({"approved": True, "measuring": True, "actions": ["cancel"],
                       "channel": channel, "point": "主听位"})
        # Exercise the handshake and binary payload. No physical audio is played.
        samples = server.capture(1, lambda: time.sleep(.1), stopping)
        np.testing.assert_array_equal(samples, np.full(48000, expected, dtype=np.float32))
        print(f"Verified {channel}: 48,000 Float32 samples from client", flush=True)
    server.update({"approved": True, "measuring": False, "points": 1, "progress": 0, "actions": ["tune"],
                   "curve": {"hz": [100, 1000, 10000], "raw": [2, 0, -1],
                             "target": [2, 0, -2], "eq": [], "verified": []}})
    deadline = time.monotonic() + 6
    while server.paired:
        if time.monotonic() >= deadline:
            raise RuntimeError("No explicit client disconnect.")
        time.sleep(.04)
    print("Verified pairing, measurement action, two uploads and disconnect.", flush=True)


def main():
    fixture = Path(__file__).parent / "AutoEQMobileTests" / "Loopback.json"
    original = fixture.read_bytes()
    if json.loads(original) != {}:
        raise ValueError("Expected an empty Loopback.json before running integration tests.")
    parser = argparse.ArgumentParser()
    parser.add_argument("--prepared", action="store_true", help="Simulator already booted and tests compiled")
    launcher = ["bash", str(Path(__file__).with_name("test-simulator.sh"))]
    if not parser.parse_args().prepared:
        subprocess.run([*launcher, "--prepare"], check=True, timeout=1080)
    host = "127.0.0.1"
    context, fingerprint = create_context(host)
    actions = Queue()
    server = MobileServer(host, context, actions.put_nowait)
    stopping = threading.Event()
    with ThreadPoolExecutor(max_workers=1) as pool:
        try:
            url = server.start() + "." + fingerprint.replace(":", "")
            server.update({"actions": [], "progress": 0, "curve": None, "output": "Test speakers"})
            fixture.write_text(json.dumps({"url": url, "number": server.pair_number}), encoding="utf8")
            result = pool.submit(exercise, server, actions, stopping)
            build = subprocess.run(launcher, timeout=900)
            if result.done():
                result.result()
            build.check_returncode()
            result.result(timeout=8)  # A skipped/missing XCTest must fail CI too.
        finally:
            stopping.set()
            server.close()
            fixture.write_bytes(original)


if __name__ == "__main__":
    main()
