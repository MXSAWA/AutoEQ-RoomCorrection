"""Unit tests for the loopback simulator initial invite deadline helper."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
from http.client import HTTPSConnection
import io
import json
import math
import os
from queue import Queue
import ssl
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit

import numpy as np

import ios.test_companion as test_companion
import room_eq.mobile_server as mobile_server
from room_eq.mobile_server import MobileServer, _HEARTBEAT
from room_eq.mobile_tls import create_context


class _FakeClock:
    def __init__(self, start: float = 1000.0):
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> float:
        self.now += seconds
        return self.now


class SimulatorDeadlineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with patch.dict(os.environ, AUTOEQ_TLS_CERT="", AUTOEQ_TLS_KEY=""):
            cls.context, cls.fingerprint = create_context("127.0.0.1")

    def setUp(self):
        self.clock = _FakeClock()
        fake_time = SimpleNamespace(monotonic=self.clock, sleep=time.sleep)
        patcher_server = patch.object(mobile_server, "time", fake_time)
        patcher_companion = patch.object(test_companion, "time", fake_time)
        patcher_server.start()
        patcher_companion.start()
        self.addCleanup(patcher_server.stop)
        self.addCleanup(patcher_companion.stop)

    def _start_loopback_server(self):
        actions = Queue()
        server = MobileServer("127.0.0.1", self.context, actions.put_nowait)
        self.addCleanup(server.close)
        url = urlsplit(server.start())
        return server, actions, url

    def _connect_client(self, url):
        client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        client.load_verify_locations(
            cadata=ssl.get_server_certificate((url.hostname, url.port), timeout=3)
        )
        conn = HTTPSConnection(url.hostname, url.port, context=client, timeout=3)
        self.addCleanup(conn.close)
        return conn

    def _post(self, conn, origin, token, path, data=None, expected=200):
        headers = {
            "Authorization": "Bearer " + token,
            "Origin": origin,
        }
        if isinstance(data, bytes):
            headers["Content-Type"] = "application/octet-stream"
        elif data is not None:
            data = json.dumps(data).encode("utf8")
            headers["Content-Type"] = "application/json"
        conn.request("POST", path, data, headers)
        response = conn.getresponse()
        body = json.loads(response.read())
        self.assertEqual(response.status, expected, body)
        return body

    def test_production_default_invite_window_stays_300_seconds(self):
        server, _, url = self._start_loopback_server()
        origin = f"https://{url.netloc}"
        token = url.fragment

        self.assertEqual(server.stage, "waiting")
        self.assertEqual(server.remaining, 300)
        self.assertFalse(server.expired)

        self.clock.advance(299)
        self.assertEqual(server.remaining, 1)
        self.assertFalse(server.expired)

        self.clock.advance(1)
        self.assertTrue(server.expired)
        self.assertEqual(server.stage, "expired")
        conn = self._connect_client(url)
        self._post(conn, origin, token, "/pair", expected=401)

        renewed = urlsplit(server.renew())
        self.assertEqual(server.remaining, 300)
        self.assertFalse(server.expired)
        self.clock.advance(300)
        self.assertTrue(server.expired)
        self._post(conn, origin, renewed.fragment, "/pair", expected=401)

    def test_simulator_invite_window_handles_slow_boot_and_caps_expiry(self):
        self.assertGreater(test_companion.SIMULATOR_INVITE_SECONDS, 300)
        self.assertLessEqual(
            test_companion.SIMULATOR_INVITE_SECONDS,
            test_companion.TEST_PROCESS_TIMEOUT,
        )

        server, actions, url = self._start_loopback_server()
        origin = f"https://{url.netloc}"
        token = url.fragment
        full_url = f"{origin}/#{token}.{self.fingerprint.replace(':', '')}"

        deadline = test_companion.extend_initial_invite_deadline(server)
        self.assertEqual(deadline, self.clock() + test_companion.SIMULATOR_INVITE_SECONDS)
        self.assertEqual(server.remaining, test_companion.SIMULATOR_INVITE_SECONDS)

        # Past the 300s production timeout, the dedicated loopback invite stays valid.
        self.clock.advance(350)
        self.assertFalse(server.expired)
        self.assertEqual(server.stage, "waiting")
        self.assertEqual(server.remaining, test_companion.SIMULATOR_INVITE_SECONDS - 350)

        # Extending a second time is rejected (no continuous renewal).
        with self.assertRaises(RuntimeError):
            test_companion.extend_initial_invite_deadline(server)
        self.assertEqual(server._deadline, deadline)

        # Reaching the bounded simulator deadline expires the invitation cleanly.
        self.clock.advance(test_companion.SIMULATOR_INVITE_SECONDS - 350)
        self.assertTrue(server.expired)
        self.assertEqual(server.stage, "expired")
        conn = self._connect_client(url)
        self._post(conn, origin, token, "/pair", expected=401)

        buf = io.StringIO()
        with redirect_stdout(buf):
            with self.assertRaisesRegex(RuntimeError, "Simulator pairing expired"):
                test_companion.exercise(server, actions, threading.Event())
        output = buf.getvalue()
        self.assertIn("stage=expired", output)
        self.assertIn("result=expired", output)
        for secret in (full_url, origin, token, server.pair_number, self.fingerprint):
            self.assertNotIn(secret, output)

    def test_real_session_uses_production_heartbeat_expiry_and_disconnect(self):
        server, _, url = self._start_loopback_server()
        origin = f"https://{url.netloc}"
        invite_token = url.fragment
        test_companion.extend_initial_invite_deadline(server)

        # Simulate a slow CI boot (420s > 300s, < 780s), then perform real HTTPS pairing.
        self.clock.advance(420)
        conn = self._connect_client(url)
        pairing = self._post(conn, origin, invite_token, "/pair")
        self.assertEqual(pairing["number"], server.pair_number)
        session_token = pairing["token"]
        self.assertNotEqual(session_token, invite_token)
        self._post(conn, origin, invite_token, "/pair", expected=401)

        # Permission updates keep the original invite deadline and do not extend it.
        invite_deadline = server._deadline
        self._post(conn, origin, session_token, "/permission", {"state": "starting"})
        self.assertEqual(server._deadline, invite_deadline)

        # Once /ready arrives, production 8s heartbeat takes over immediately.
        self.clock.advance(10)
        ready_at = self.clock()
        self._post(
            conn,
            origin,
            session_token,
            "/ready",
            {"rate": 48000, "device": "Simulator", "processing": "Test"},
        )
        self.assertEqual(server.stage, "ready")
        self.assertEqual(server._deadline, ready_at + _HEARTBEAT)

        # Polling before 8s refreshes the heartbeat.
        self.clock.advance(_HEARTBEAT - 1)
        self._post(conn, origin, session_token, "/poll")
        self.assertEqual(server._deadline, self.clock() + _HEARTBEAT)

        # Missing a heartbeat expires the session even though < 780s have elapsed.
        self.clock.advance(_HEARTBEAT + 0.1)
        self.assertTrue(server.expired)
        self.assertFalse(server.paired)
        self.assertIsNone(server.info)
        self._post(conn, origin, session_token, "/poll", expected=401)

    def test_real_session_disconnect_and_close_revoke_immediately(self):
        # Explicit /disconnect after slow-boot pairing.
        server1, _, url1 = self._start_loopback_server()
        origin1 = f"https://{url1.netloc}"
        test_companion.extend_initial_invite_deadline(server1)
        self.clock.advance(400)
        conn1 = self._connect_client(url1)
        token1 = self._post(conn1, origin1, url1.fragment, "/pair")["token"]
        self._post(
            conn1,
            origin1,
            token1,
            "/ready",
            {"rate": 48000, "device": "Simulator", "processing": "Test"},
        )
        self._post(conn1, origin1, token1, "/disconnect", {})
        self.assertFalse(server1.paired)
        self.assertTrue(server1.expired)
        self.assertIsNone(server1.info)
        self._post(conn1, origin1, token1, "/poll", expected=401)

        # Server close after slow-boot pairing.
        server2, _, url2 = self._start_loopback_server()
        origin2 = f"https://{url2.netloc}"
        test_companion.extend_initial_invite_deadline(server2)
        self.clock.advance(400)
        conn2 = self._connect_client(url2)
        token2 = self._post(conn2, origin2, url2.fragment, "/pair")["token"]
        self._post(
            conn2,
            origin2,
            token2,
            "/ready",
            {"rate": 48000, "device": "Simulator", "processing": "Test"},
        )
        server2.close()
        self.assertFalse(server2.paired)
        self.assertTrue(server2.expired)
        self.assertIsNone(server2.info)

    def test_exercise_succeeds_after_slow_boot_and_logs_without_secrets(self):
        server, actions, url = self._start_loopback_server()
        origin = f"https://{url.netloc}"
        invite_token = url.fragment
        full_url = f"{origin}/#{invite_token}.{self.fingerprint.replace(':', '')}"
        test_companion.extend_initial_invite_deadline(server)
        self.clock.advance(360)

        stopping = threading.Event()
        buf = io.StringIO()

        def run_exercise():
            with redirect_stdout(buf):
                test_companion.exercise(server, actions, stopping)

        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(run_exercise)
            try:
                conn = self._connect_client(url)
                session_token = self._post(conn, origin, invite_token, "/pair")["token"]
                self._post(
                    conn,
                    origin,
                    session_token,
                    "/ready",
                    {"rate": 48000, "device": "Simulator", "processing": "Test"},
                )
                deadline = time.monotonic() + 3
                while True:
                    snap = self._post(conn, origin, session_token, "/poll")
                    if "main" in snap.get("actions", []):
                        break
                    if time.monotonic() >= deadline:
                        self.fail("Server did not publish 'main' action.")
                    time.sleep(0.01)
                self._post(conn, origin, session_token, "/action", {"action": "main"})
                for expected in (0.125, -0.25):
                    deadline = time.monotonic() + 3
                    while True:
                        capture = self._post(conn, origin, session_token, "/poll")["capture"]
                        if capture and capture["phase"] == "start":
                            job_id = capture["id"]
                            break
                        if time.monotonic() >= deadline:
                            self.fail("Server did not start capture job.")
                        time.sleep(0.01)
                    self._post(conn, origin, session_token, "/started", {"id": job_id})
                    deadline = time.monotonic() + 3
                    while True:
                        capture = self._post(conn, origin, session_token, "/poll")["capture"]
                        if capture and capture["phase"] == "stop":
                            break
                        if time.monotonic() >= deadline:
                            self.fail("Server did not transition capture to stop.")
                        time.sleep(0.01)
                    payload = np.full(48000, expected, dtype="<f4").tobytes()
                    self._post(conn, origin, session_token, "/pcm/" + job_id, payload)
                self._post(conn, origin, session_token, "/disconnect", {})
                future.result(timeout=5)
            finally:
                stopping.set()

        output = buf.getvalue()
        self.assertIn("result=ready", output)
        self.assertIn("Verified pairing, measurement action, two uploads and disconnect.", output)
        for secret in (full_url, origin, invite_token, session_token, server.pair_number, self.fingerprint):
            self.assertNotIn(secret, output)

    def test_non_loopback_and_invalid_states_or_limits_are_rejected(self):
        # Non-127.0.0.1 hosts (including private LAN addresses) must never be relaxed.
        for host in ("192.168.1.10", "10.0.0.5", "172.16.0.2", "127.0.0.2"):
            server = MobileServer(host, self.context, lambda _: None)
            before = server._deadline
            with self.assertRaises(ValueError):
                test_companion.extend_initial_invite_deadline(server)
            self.assertEqual(server._deadline, before)

        # Unstarted loopback server is rejected.
        unstarted = MobileServer("127.0.0.1", self.context, lambda _: None)
        with self.assertRaises(RuntimeError):
            test_companion.extend_initial_invite_deadline(unstarted)
        self.assertEqual(unstarted._deadline, math.inf)

        # Invalid or excessive bounds are rejected without mutating the 300s default.
        server, _, url = self._start_loopback_server()
        origin = f"https://{url.netloc}"
        default_deadline = server._deadline
        for bad in (
            0,
            -1,
            test_companion.SIMULATOR_INVITE_SECONDS + 1,
            test_companion.TEST_PROCESS_TIMEOUT + 1,
            math.inf,
            math.nan,
            True,
        ):
            with self.assertRaises(ValueError):
                test_companion.extend_initial_invite_deadline(server, bad)
            self.assertEqual(server._deadline, default_deadline)

        # Bound listener address must also be 127.0.0.1.
        with patch.object(server._http, "server_address", ("192.168.1.10", server.port)):
            with self.assertRaises(ValueError):
                test_companion.extend_initial_invite_deadline(server)
        self.assertEqual(server._deadline, default_deadline)

        # Once paired, even an unextended loopback server cannot be extended.
        conn = self._connect_client(url)
        self._post(conn, origin, url.fragment, "/pair")
        with self.assertRaises(RuntimeError):
            test_companion.extend_initial_invite_deadline(server)
        self.assertEqual(server._deadline, default_deadline)


if __name__ == "__main__":
    unittest.main()
