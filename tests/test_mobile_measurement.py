"""Synthetic stereo loopback, with neither a sound card nor an APO configuration."""

from contextlib import ExitStack
import os
import unittest
from unittest.mock import Mock, patch

import numpy as np

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
from PySide6.QtWidgets import QApplication, QMessageBox
from PySide6.QtCore import QTimer

from room_eq import apo, audio
from room_eq.main_window import MainWindow
from room_eq.workers import MeasurementWorker


class SimulatedPhone:
    info = {"rate": 48000, "device": "手机", "processing": "已请求关闭自动增益"}
    expired = False
    paired = True

    def __init__(self):
        self.snapshot = {}
        self.captures = []

    def update(self, snapshot):
        self.snapshot = snapshot

    def close(self):
        self.expired = True
        self.paired = False
        self.info = None

    def stream(self, kind, idx, fs, spec, callback, channels):
        assert kind == "output" and channels == 2 and fs == 48000
        driver = Mock(active=False)

        def output():
            chunks = []
            while True:
                block = np.zeros((1024, channels), np.float32)
                try:
                    callback(block, 1024, None, None)
                except audio.sd.CallbackStop:
                    chunks.append(block)
                    break
                chunks.append(block)
            self.captures.append(np.concatenate(chunks))

        driver.start.side_effect = output
        return driver, idx, fs

    def capture(self, seconds, play, cancel):
        play()
        frames = self.captures[-1]
        assert abs(len(frames) / 48000 - seconds) < .025
        # Delay the right speaker by 1 ms, plus arbitrary network start latency.
        rec = .63 * frames[:, 0] + .51 * np.roll(frames[:, 1], 48)
        return np.pad(rec, (8103, 7800))


class MobileWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        devices = [{"name": "Speakers", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 0}]
        stack = self.enterContext(ExitStack())
        stack.enter_context(patch.object(audio, "list_devices", return_value=(devices, [{"name": "MME"}])))
        stack.enter_context(patch.object(audio, "default_pair", return_value=(0, None)))
        stack.enter_context(patch.object(apo, "read_state", return_value={"installed": False}))
        stack.enter_context(patch.object(apo, "helper_ready", return_value=False))
        settings = Mock()
        settings.value.side_effect = lambda key, default=None: default
        self.w = MainWindow(settings=settings)
        self.addCleanup(self.w.close)
        self.phone = SimulatedPhone()
        self.w.mobile.server = self.phone

    def test_full_stereo_measurement_without_local_input(self):
        w = self.w
        self.assertFalse(w.btn_work_measure.isEnabled())
        w.mobile.activate()
        self.assertTrue(w.btn_work_measure.isEnabled())
        self.assertFalse(w.btn_rta.isEnabled())
        self.assertIn("main", self.phone.snapshot["actions"])
        self.assertEqual(self.phone.snapshot["points"], 0)
        self.assertIs(self.phone.snapshot["measuring"], False)
        self.assertIs(self.phone.snapshot["verifying"], False)
        with patch.object(w, "_begin_measure") as begin, patch.object(QMessageBox, "question") as ask:
            w.mobile.dispatch(self.phone, "main")
            ask.assert_not_called()
            params = begin.call_args.args[0]
        self.assertIsNone(params["in_spec"])
        params.update(stereo=True, duration=3, noise_preroll=.75, measure_alignment=True)
        worker = MeasurementWorker(0, None, params)
        checks, results, errors = [], [], []
        worker.level_check_ready.connect(checks.append)
        worker.error.connect(errors.append)
        worker.result_ready.connect(results.append)
        with (patch.object(audio, "resolve_device", return_value=0),
              patch.object(audio.sd, "query_devices", return_value={"max_output_channels": 2, "default_samplerate": 48000}),
              patch.object(audio.sd, "check_output_settings"),
              patch.object(audio.sd, "check_input_settings", side_effect=AssertionError("Local mic opened")),
              patch.object(audio, "_open_with_retry", side_effect=self.phone.stream)):
            worker.run()
        self.assertEqual(errors, [])
        self.assertTrue(checks[0]["passed"])
        self.assertEqual(len(self.phone.captures), 4)
        self.assertAlmostEqual(results[0]["arrival_difference_ms"], 1, delta=.03)
        self.assertNotIn("mobile", results[0])
        w._active_measurement = params
        w._set_measuring(True)
        w._on_level_check_ready(checks[0])
        w._on_measure_finished(results[0])
        w.mobile.tick()
        self.assertIn("left", self.phone.snapshot["actions"])
        self.assertEqual(self.phone.snapshot["points"], 1)
        self.assertNotIn("right", w.mobile.actions())
        self.assertTrue(w._capture_settings()["skip_level_check"])
        self.assertEqual(len(self.phone.snapshot["curve"]["raw"]), 200)
        with patch.object(w, "measure_points", w.measure_points * 5):
            w.mobile.tick()
            self.assertEqual(self.phone.snapshot["points"], 3)
            self.assertNotIn("left", self.phone.snapshot["actions"])
            self.assertNotIn("right", self.phone.snapshot["actions"])
        w.mobile.disconnect()
        self.assertFalse(w._level_check_passed)
        self.assertFalse(w.btn_work_measure.isEnabled())
        self.assertTrue(w.btn_rta.isEnabled())
        w.mobile.server = SimulatedPhone()
        w.mobile.activate()
        self.assertNotIn("left", w.mobile.actions())
        self.assertEqual(w.mobile.server.snapshot["points"], 0)
        self.assertIsNone(w.mobile.curve())
        self.assertFalse(w._capture_settings()["skip_level_check"])

    def test_stale_actions_and_auto_apply_blocked(self):
        w = self.w
        w.mobile.activate()
        with patch.object(w, "_start_measure") as measure:
            w.mobile.dispatch(SimulatedPhone(), "main")
            w.mobile.dispatch(self.phone, "left")
            measure.assert_not_called()
        self.assertFalse(w.chk_auto_apply.isEnabled())
        self.assertNotIn("apply", w.mobile.actions())
        w._active_measurement = {"mobile": self.phone, "point_index": 0}
        w._set_measuring(True)
        w._on_sweep_started(1, 2)
        w.mobile.tick()
        self.assertEqual(self.phone.snapshot["actions"], ["cancel"])
        self.assertEqual(self.phone.snapshot["channel"], "右声道")
        self.assertIs(self.phone.snapshot["measuring"], True)
        self.assertIs(self.phone.snapshot["verifying"], False)
        w._active_measurement["verify"] = True
        w.mobile.tick()
        self.assertIs(self.phone.snapshot["verifying"], True)
        self.phone.close()
        with patch.object(w, "_cancel_measure") as cancel:
            w.mobile.tick()
            cancel.assert_called_once()
        self.assertIsNone(w.mobile.spec)
        w._set_measuring(False)

    def test_upload_error_does_not_replay_sweep(self):
        worker = MeasurementWorker(0, None, {})
        with patch.object(audio, "measure", side_effect=RuntimeError("手机已离线")) as record:
            with self.assertRaisesRegex(RuntimeError, "手机已离线"):
                worker._record_channel({"mobile": self.phone})
        record.assert_called_once()

    def test_pc_authorization_gate_and_disconnect_button(self):
        w = self.w
        w.mobile.server = None
        seen = []
        server = self.phone
        server.pair_number = "006142"
        server.start = Mock(return_value="https://127.0.0.1:443/#test")

        def accept_phone():
            dialog = w.mobile.dialog
            seen.append((dialog.status.text(), server.snapshot["actions"], dialog.allow.isEnabled()))
            dialog.accept()

        with patch("room_eq.mobile.interfaces", return_value={"127.0.0.1": "测试网络"}), \
             patch("room_eq.mobile.MobileServer", return_value=server), \
             patch("room_eq.mobile.create_context", return_value=(None, "00" * 32)):
            QTimer.singleShot(0, accept_phone)
            w.btn_mobile.click()
        self.assertIn("006142", seen[0][0])
        self.assertEqual(seen[0][1:], ([], True))
        self.assertTrue(server.snapshot["approved"])
        self.assertIn("main", server.snapshot["actions"])
        w.btn_mobile.click()
        self.assertTrue(server.expired)
        self.assertIsNone(w.mobile.spec)

    def test_remote_apply_requires_local_consent(self):
        w = self.w
        w.mobile.activate()
        with (patch.object(w.mobile, "actions", return_value=["apply"]),
              patch.object(w, "_apply_eq") as apply,
              patch.object(QMessageBox, "question", side_effect=[QMessageBox.Cancel, QMessageBox.Ok])):
            w.mobile.dispatch(self.phone, "apply")
            apply.assert_not_called()
            w.mobile.dispatch(self.phone, "apply")
            apply.assert_called_once()

    def test_native_pairing_qr_fits_with_certificate_and_long_address(self):
        from room_eq.mobile import qr_pixmap
        code = qr_pixmap("https://192.168.100.111:65535/#" + "t" * 43 + "." + "AF" * 32)
        self.assertFalse(code.isNull())
        self.assertLessEqual(code.width(), 244)
        self.assertEqual(code.width(), code.height())

    def test_permission_hints_until_first_audio(self):
        from room_eq.mobile import PairDialog

        c = self.w.mobile
        c.server = None
        phone = Mock(paired=True, info=None, expired=False, pair_number="026349", permission="", remaining=143)
        phone.start.return_value = "https://127.0.0.1:50001/#test"
        with (patch("room_eq.mobile.interfaces", return_value={"127.0.0.1": "测试网络"}),
              patch("room_eq.mobile._probe"),
              patch("room_eq.mobile.MobileServer", return_value=phone),
              patch("room_eq.mobile.create_context", return_value=(None, "00" * 32))):
            dialog = PairDialog(c)
            self.addCleanup(dialog.close)
            for state, text in (("", "等待启用"), ("starting", "正在启用"), ("denied", "未授权"),
                                ("noaudio", "未收到"), ("unavailable", "不可用")):
                phone.permission = state
                dialog.update_state()
                self.assertIn(text, dialog.status.text())
                self.assertIn("2:23", dialog.status.text())
                self.assertEqual(dialog.code.text(), "026349")
                self.assertFalse(dialog.allow.isEnabled())
                self.assertEqual(phone.update.call_args.args[0]["actions"], [])
            self.assertIn("Safari", dialog.hint.text())
            phone.info = SimulatedPhone.info
            dialog.update_state()
            self.assertTrue(dialog.allow.isEnabled())
            self.assertIn("48000", dialog.status.text())

    def test_renew_same_adapter_and_cleanup_on_switch_or_cancel(self):
        from room_eq.mobile import PairDialog

        c = self.w.mobile
        c.server = None
        first = Mock(paired=False, info=None, expired=False, stage="waiting", remaining=299)
        first.start.return_value = "https://192.168.3.5:50001/#one"
        first.renew.return_value = "https://192.168.3.5:50001/#two"
        second = Mock(paired=False, info=None, expired=False, stage="tcp", remaining=299)
        second.start.return_value = "https://192.168.4.5:50002/#three"
        with (patch("room_eq.mobile.interfaces", return_value={"192.168.3.5":"WLAN", "192.168.4.5":"LAN"}),
              patch("room_eq.mobile._probe"),
              patch("room_eq.mobile.MobileServer", side_effect=[first, second]),
              patch("room_eq.mobile.create_context", return_value=(None, "00" * 32))):
            dialog = PairDialog(c)
            self.addCleanup(dialog.close)
            lease = c.access = Mock(state="active")
            dialog.restart()
            first.renew.assert_called_once()
            lease.revoke.assert_not_called()
            self.assertNotIn("#", dialog.address.text())
            self.assertIn("4:59", dialog.status.text())
            dialog.adapters.setCurrentIndex(1)
            first.close.assert_called_once()
            lease.revoke.assert_called_once()
            lease.state = "closed"
            self.assertIsNone(c.access)
            self.assertIn("HTTPS", dialog.status.text())
            second.expired = True
            second.reason = "手机未授权麦克风"
            dialog.update_state()
            second.close.assert_called_once()
            self.assertIn("未授权", dialog.status.text())
            self.assertFalse(dialog.allow.isEnabled())
