"""Run hosted XCTest against the real desktop server with no sound hardware.

From the repository root on macOS: python3 -m ios.test_companion
The fixture is a test-bundle resource only. Never expose the listener to the LAN.
"""

from concurrent.futures import ThreadPoolExecutor
import argparse
import json
import math
from pathlib import Path
from queue import Queue
import subprocess
import threading
import time
from weakref import WeakSet

import numpy as np

from room_eq.mobile_server import MobileServer
from room_eq.mobile_tls import create_context


LOOPBACK_HOST = "127.0.0.1"
TEST_PROCESS_TIMEOUT = 900
SIMULATOR_INVITE_SECONDS = 780
_EXTENDED_SERVERS: WeakSet[MobileServer] = WeakSet()


def extend_initial_invite_deadline(server: MobileServer, seconds: float = SIMULATOR_INVITE_SECONDS) -> float:
    """Extend the initial invite window once for the dedicated 127.0.0.1 simulator server."""
    if not isinstance(server, MobileServer):
        raise TypeError("Expected a MobileServer instance.")
    if isinstance(seconds, bool) or not isinstance(seconds, (int, float)) or not math.isfinite(seconds):
        raise ValueError("Simulator invite window must be a finite number of seconds.")
    if seconds <= 0 or seconds > SIMULATOR_INVITE_SECONDS or seconds > TEST_PROCESS_TIMEOUT:
        raise ValueError(f"Simulator invite window must be within (0, {SIMULATOR_INVITE_SECONDS}] seconds.")
    if server._host != LOOPBACK_HOST:
        raise ValueError("Simulator invite window is restricted to 127.0.0.1 loopback servers.")
    with server._cv:
        if server._http is None:
            raise RuntimeError("Server must be started before extending the initial invite window.")
        if server._http.server_address[0] != LOOPBACK_HOST:
            raise ValueError("Simulator invite window is restricted to 127.0.0.1 loopback servers.")
        if server in _EXTENDED_SERVERS:
            raise RuntimeError("Initial simulator invite window has already been extended.")
        if server.expired or not server._code or server._session is not None or server._info is not None:
            raise RuntimeError("Initial simulator invite window can only be set before pairing.")
        deadline = time.monotonic() + float(seconds)
        server._deadline = deadline
        _EXTENDED_SERVERS.add(server)
        return deadline


def exercise(server: MobileServer, actions: Queue, stopping: threading.Event):
    started = time.monotonic()
    stage = server.stage
    print(f"Waiting for simulator: stage={stage} remaining={server.remaining}s", flush=True)
    while not server.info:
        if stopping.wait(.04):
            elapsed = time.monotonic() - started
            print(f"Simulator wait failed: stage={server.stage} waited={elapsed:.1f}s result=stopped", flush=True)
            raise RuntimeError("The simulator did not reach microphone readiness.")
        if server.expired:
            elapsed = time.monotonic() - started
            print(f"Simulator wait failed: stage={server.stage} waited={elapsed:.1f}s result=expired", flush=True)
            raise RuntimeError("Simulator pairing expired.")
        current = server.stage
        if current != stage:
            elapsed = time.monotonic() - started
            print(
                f"Simulator progress: stage={current} waited={elapsed:.1f}s remaining={server.remaining}s",
                flush=True,
            )
            stage = current
    elapsed = time.monotonic() - started
    print(f"Simulator ready: stage={server.stage} waited={elapsed:.1f}s result=ready", flush=True)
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
    host = LOOPBACK_HOST
    context, fingerprint = create_context(host)
    actions = Queue()
    server = MobileServer(host, context, actions.put_nowait)
    stopping = threading.Event()
    with ThreadPoolExecutor(max_workers=1) as pool:
        try:
            url = server.start() + "." + fingerprint.replace(":", "")
            extend_initial_invite_deadline(server)
            print(
                f"Simulator loopback invite window: {SIMULATOR_INVITE_SECONDS}s (stage={server.stage})",
                flush=True,
            )
            server.update({"actions": [], "progress": 0, "curve": None, "output": "Test speakers"})
            fixture.write_text(json.dumps({"url": url, "number": server.pair_number}), encoding="utf8")
            result = pool.submit(exercise, server, actions, stopping)
            build = subprocess.run(launcher, timeout=TEST_PROCESS_TIMEOUT)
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
