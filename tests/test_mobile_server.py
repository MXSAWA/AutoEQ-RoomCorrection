"""Exercise the same HTTPS flow as the phone, entirely over loopback."""

from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPSConnection
import json
import os
import ssl
import threading
import time
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit

import numpy as np

from room_eq.mobile_server import MobileServer
from room_eq.mobile_tls import create_context


class PhoneTransport(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with patch.dict(os.environ, AUTOEQ_TLS_CERT="", AUTOEQ_TLS_KEY=""):
            cls.context, _ = create_context("127.0.0.1")

    def setUp(self):
        self.actions = []
        self.server = MobileServer("127.0.0.1", self.context, self.actions.append)
        self.addCleanup(self.server.close)
        url = urlsplit(self.server.start())
        self.token = url.fragment
        self.origin = f"https://{url.netloc}"
        client = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        client.load_verify_locations(cadata=ssl.get_server_certificate((url.hostname, url.port), timeout=3))
        self.conn = HTTPSConnection(url.hostname, url.port, context=client, timeout=3)
        self.addCleanup(self.conn.close)

    def post(self, path, data=None, expected=200, **headers):
        if isinstance(data, bytes):
            headers["Content-Type"] = "application/octet-stream"
        elif data is not None:
            data = json.dumps(data).encode()
            headers["Content-Type"] = "application/json"
        headers.setdefault("Authorization", "Bearer " + self.token)
        headers.setdefault("Origin", self.origin)
        self.conn.request("POST", path, data, headers)
        response = self.conn.getresponse()
        body = json.loads(response.read())
        self.assertEqual(response.status, expected, body)
        return body

    def ready(self):
        pairing = self.post("/pair")
        self.assertEqual(pairing["number"], self.server.pair_number)
        self.assertRegex(pairing["number"], r"^\d{6}$")
        self.token = pairing["token"]
        self.post("/ready", {"rate": 48000, "device": "内置麦克风", "processing": "降噪关闭"})
        self.assertEqual(self.server.info["rate"], 48000)

    def wait_for(self, phase):
        end = time.monotonic() + 3
        while time.monotonic() < end:
            capture = self.post("/poll")["capture"]
            if capture and capture["phase"] == phase:
                return capture["id"]
            time.sleep(.01)
        self.fail(f"Missing phase {phase}")

    def test_rotate_invitation_keeps_listener_and_rejects_old_tokens(self):
        port = self.server.port
        self.assertGreater(port, 0)
        self.assertGreater(self.server.remaining, 295)
        self.conn.request("GET", "/")
        self.conn.getresponse().read()
        self.assertEqual(self.server.stage, "page")
        old = self.token
        new = urlsplit(self.server.renew())
        self.assertEqual(new.port, port)
        self.assertNotEqual(new.fragment, old)
        self.post("/pair", expected=401)
        self.token = new.fragment
        self.ready()
        self.assertEqual(self.server.stage, "ready")
        other = urlsplit(self.server.renew())
        self.assertEqual(other.port, port)
        self.post("/poll", expected=401)
        self.assertIsNone(self.server.info)
        self.token = other.fragment
        self.ready()
        self.server.update({"approved": True})
        with self.assertRaises(RuntimeError):
            self.server.renew()

    def test_permission_failure_is_distinct_from_timeout(self):
        self.token = self.post("/pair")["token"]
        self.assertEqual(self.server.stage, "paired")
        self.post("/disconnect", {"reason": "microphone"})
        self.assertIn("麦克风", self.server.reason)
        self.assertEqual(self.server.stage, "expired")
        self.server.renew()
        self.assertEqual(self.server.reason, "")
        self.assertEqual(self.server.stage, "waiting")

    def test_permission_retry_uses_original_invitation_then_live_heartbeat(self):
        deadline = self.server._deadline
        self.post("/permission", {"state": "starting"}, 401)
        self.token = self.post("/pair")["token"]
        self.assertEqual(self.server._deadline, deadline)
        self.assertGreater(self.server.remaining, 295)
        for state in ("starting", "denied", "unavailable", "noaudio", "starting"):
            self.post("/permission", {"state": state})
            self.assertEqual(self.server.permission, state)
            self.assertIsNone(self.server.info)
            self.assertIsNone(self.post("/poll")["capture"])
            self.assertEqual(self.server._deadline, deadline)
        for invalid in ("ready", [], None):
            self.post("/permission", {"state": invalid}, 400)
        self.post("/action", {"action": "level"}, 409)
        self.assertEqual(self.actions, [])
        # Even a first sample near the QR deadline starts a full heartbeat.
        before = time.monotonic()
        self.server._deadline = before + 2
        self.post("/ready", {"rate": 44100, "device": "iPhone", "processing": "未知"})
        self.assertGreaterEqual(self.server._deadline, before + 8)
        self.assertLessEqual(self.server._deadline, time.monotonic() + 8)
        self.assertEqual(self.server.permission, "")
        self.post("/permission", {"state": "denied"}, 409)
        self.assertEqual(self.server.stage, "ready")
        self.server._deadline = time.monotonic() + 2
        self.post("/poll")
        self.assertGreater(self.server._deadline, time.monotonic() + 6)

    def test_permission_cannot_extend_expired_invitation(self):
        self.token = self.post("/pair")["token"]
        self.post("/permission", {"state": "denied"})
        self.server._deadline = time.monotonic() - 1
        self.post("/permission", {"state": "starting"}, 401)
        self.post("/ready", {"rate": 44100, "device": "iPhone", "processing": "未知"}, 401)
        self.assertEqual(self.server.stage, "expired")
        self.assertEqual(self.server.permission, "")
        self.assertIsNone(self.server.info)

    def test_lost_input_and_interruption_abort_before_playback(self):
        for reason, expected in (("input", "输入已变化"), ("interrupted", "录音中断")):
            with self.subTest(reason=reason), ThreadPoolExecutor(1) as pool:
                self.token = urlsplit(self.server.renew()).fragment
                self.ready()
                played = threading.Event()
                result = pool.submit(self.server.capture, .1, played.set, threading.Event())
                self.wait_for("start")
                self.post("/disconnect", {"reason": reason})
                with self.assertRaisesRegex(RuntimeError, "断开"):
                    result.result(timeout=2)
                self.assertFalse(played.is_set())
                self.assertIn(expected, self.server.reason)
                self.assertIsNone(self.server.info)

    def test_pairing_origin_replay_and_revocation(self):
        self.assertFalse(self.server.paired)
        self.assertIsNone(self.server.info)
        self.conn.request("GET", "/")
        response = self.conn.getresponse()
        self.assertEqual(response.status, 200)
        self.assertIn("frame-ancestors 'none'", response.headers["Content-Security-Policy"])
        self.assertNotIn(self.token.encode(), response.read())
        self.conn.request("GET", "/microphone.js")
        response = self.conn.getresponse()
        self.assertEqual(response.status, 200)
        self.assertEqual(response.headers.get_content_type(), "text/javascript")
        self.assertTrue(response.read())
        self.conn.request("GET", "/../mobile_server.py")
        response = self.conn.getresponse()
        self.assertEqual(response.status, 404)
        response.read()
        self.post("/poll", expected=401)
        self.post("/pair", expected=403, Origin="https://example.org")
        self.post("/pair", expected=403, Host="example.org")
        code = self.token
        self.ready()
        self.assertNotEqual(code, self.token)
        self.post("/pair", expected=401, Authorization="Bearer " + code)
        self.post("/poll", expected=401, Authorization="Bearer " + code)
        self.assertTrue(self.server.paired)
        self.post("/ready", {"rate": 8000}, 400)
        self.post("/ready", {"rate": 44100, "device": "其他", "processing": "未知"}, 409)
        self.post("/disconnect")
        self.assertFalse(self.server.paired)
        self.assertTrue(self.server.expired)
        self.assertIsNone(self.server.info)
        self.post("/poll", expected=401)

    def test_only_enabled_actions_dispatched_and_rate_limited(self):
        self.ready()
        snapshot = {"actions": ["main", "cancel"], "output": "音箱", "progress": 0}
        self.server.update(snapshot)
        self.assertEqual(self.post("/poll"), {**snapshot, "capture": None})
        self.post("/action", {"action": "apply"}, 409)
        self.post("/action", {"action": "main"})
        self.post("/action", {"action": "main"}, 429)
        self.post("/action", {"action": "cancel"})
        self.assertEqual(self.actions, ["main", "cancel"])
        self.post("/action", b"x" * 2049, 413)

    def test_capture_requires_ack_and_current_job_and_round_trips_pcm(self):
        self.ready()
        play = threading.Event()
        cancel = threading.Event()
        samples = np.linspace(-.4, .4, 4800, dtype="<f4")
        with ThreadPoolExecutor(1) as pool:
            result = pool.submit(self.server.capture, .1, play.set, cancel)
            try:
                job = self.wait_for("start")
                self.post("/started", {"id": "old"}, 409)
                self.assertFalse(play.is_set())
                self.post("/pcm/" + job, samples.tobytes(), 409)
                self.post("/started", {"id": job})
                self.assertTrue(play.wait(1))
                self.assertEqual(self.wait_for("stop"), job)
                self.post("/pcm/old", samples.tobytes(), 409)
                self.post("/pcm/" + job, b"x" * 3, 413)
                self.post("/pcm/" + job, samples.tobytes())
                np.testing.assert_array_equal(result.result(timeout=2), samples)
                self.assertIsNone(self.post("/poll")["capture"])
                self.post("/pcm/" + job, samples.tobytes(), 409)
            finally:
                cancel.set()

    def test_cancel_and_disconnect_abort_waiters(self):
        self.ready()
        played = threading.Event()
        with ThreadPoolExecutor(1) as pool:
            cancel = threading.Event()
            result = pool.submit(self.server.capture, 2, played.set, cancel)
            self.wait_for("start")
            cancel.set()
            with self.assertRaisesRegex(RuntimeError, "取消"):
                result.result(timeout=2)
            self.assertIsNone(self.post("/poll")["capture"])
            result = pool.submit(self.server.capture, 2, played.set, threading.Event())
            self.wait_for("start")
            self.post("/disconnect")
            with self.assertRaisesRegex(RuntimeError, "断开"):
                result.result(timeout=2)
        self.assertFalse(played.is_set())

    def test_playback_failure_and_nonfinite_pcm_do_not_leave_pending_jobs(self):
        self.ready()
        with ThreadPoolExecutor(1) as pool:
            def failure():
                raise RuntimeError("音箱已断开")

            result = pool.submit(self.server.capture, .1, failure, threading.Event())
            self.post("/started", {"id": self.wait_for("start")})
            with self.assertRaisesRegex(RuntimeError, "音箱已断开"):
                result.result(timeout=2)
            result = pool.submit(self.server.capture, .1, lambda: None, threading.Event())
            self.post("/started", {"id": self.wait_for("start")})
            path = "/pcm/" + self.wait_for("stop")
            self.post(path, np.full(4800, np.nan, dtype="<f4").tobytes(), 400)
            with self.assertRaisesRegex(RuntimeError, "上传失败"):
                result.result(timeout=2)
            self.assertIsNone(self.post("/poll")["capture"])

    def test_expiry_invalidates_session_and_rejects_non_lan_addresses(self):
        for host in ("0.0.0.0", "1.1.1.1", "::"):
            with self.assertRaises(ValueError):
                MobileServer(host, self.context, self.actions.append)
        self.ready()
        self.server._deadline = time.monotonic() - 1
        self.post("/poll", expected=401)
        self.assertTrue(self.server.expired)
        self.assertIsNone(self.server.info)
