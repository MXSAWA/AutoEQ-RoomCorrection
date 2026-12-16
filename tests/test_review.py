"""Offline end-to-end tests. No access to sound devices or Equalizer APO."""
from contextlib import ExitStack
from dataclasses import replace
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import numpy as np
from PySide6.QtWidgets import QApplication, QFileDialog, QMessageBox
from room_eq import apo, audio, experience, review, tuning, projects, preferences
from room_eq.main_window import MainWindow
from test_device_selection import MemorySettings


class ReviewTests(unittest.TestCase):
    def test_shape_requires_both_channels_and_stable_reference(self):
        expected = np.tile(np.sin(np.linspace(0, 7, 128)) * 4, (2, 1))
        self.assertEqual(review.check_response(expected, expected), "实测相符")
        self.assertEqual(review.check_response(expected, np.zeros_like(expected)), "实测不符")
        self.assertNotEqual(review.check_response(expected, expected + 4), "实测相符")
        self.assertNotEqual(review.check_response(expected, expected * [[1], [0]]), "实测相符")
        self.assertNotEqual(review.check_response(expected * 0, expected * 0), "实测相符")

    def test_suggest_and_reject_tradeoffs(self):
        f = np.geomspace(20, 16000, 480)
        bank = [tuning.PeakFilter(100, 5, .7)]
        estimated = np.tile(tuning.combined_response(f, bank, 48000), (2, 1))
        e = review.Evidence(f, f > 0, estimated * 0, estimated, estimated, f * 0, "实测相符")
        args = (bank, []), (100, 80), 48000
        self.assertEqual(review.suggest(e, *args), (50, 80))
        self.assertIsNone(review.suggest(replace(e, status="实测不符"), *args))
        self.assertTrue(replace(e, observed=estimated / 2).improves(e))
        self.assertFalse(replace(e, observed=estimated * [[0], [1.2]]).improves(e))
        self.assertFalse(replace(e, observed=estimated / 2, valid=f > 100).improves(e))

    def test_preference_consistency_and_limits(self):
        self.assertEqual(experience.preference((0, 0), [1, 1, 1, -1]), (1, 0))
        self.assertEqual(experience.preference((0, 3), [-1, 1, 0, 1]), (0, 3))


class ReviewWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        devices = [{"name": "Dummy", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 1}]
        self.state = {"enabled": False, "installed": True, "attached": 1}
        for obj, name, value in (
            (audio, "list_devices", (devices, [{"name": "Windows WASAPI"}])),
            (audio, "default_pair", (0, 0)), (apo, "read_state", self.state),
            (apo, "helper_ready", True), (apo, "match_endpoint", {"eapo": True}),
            (QMessageBox, "question", QMessageBox.Ok), (QMessageBox, "information", None),
            (QMessageBox, "warning", None),
        ):
            stack.enter_context(patch.object(obj, name, return_value=value))
        self.write = stack.enter_context(patch.object(apo, "apply_correction", side_effect=self.apply))
        self.w = w = MainWindow(settings=MemorySettings())
        self.addCleanup(w.close)
        f = np.geomspace(20, 20000, 1800)
        peak = 12 * np.exp(-.5 * (np.log2(f / 110) / .15) ** 2)
        self.base = dict(f=f, raw_db=peak, clip=.3, fs=48000, channels=1, f0=20, f1=20000,
                         setup=w._measurement_setup(), capture_reference_db=-20.)
        w.chk_guide.setChecked(True)
        w._on_measure_finished(self.base)
        self.assertTrue(w._auto_plan.single_position)
        self.assertEqual(w._workbench_stage, "plan")
        self.write.assert_not_called()

    def apply(self, graphic_line, preamp_db_value, expected_eq):
        self.assertEqual(expected_eq, self.state["eq"])
        self.state["eq"] = dict(text=graphic_line, preamp=preamp_db_value)
        return {"ok": True}

    def verify(self):
        w = self.w
        eq = w.current_eq
        w._last_level_setup = w._measurement_setup()
        w._level_check_passed = True
        old = dict(text=eq["text"], preamp=eq["preamp"])
        self.state.update(enabled=True, eq=old)
        w._verify_eq = old
        w._finish_verify_measure(dict(self.base, raw_db=self.base["raw_db"] + eq["corr"],
                                      capture_reference_db=-20 + eq["preamp"]))
        self.assertTrue(w.verify_curve["evidence"].matched)
        self.assertTrue(w.btn_refine.isEnabled())
        return old

    def test_guided_verification_pdf_snapshot_and_repeat(self):
        w = self.w
        self.verify()
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "report.pdf"
            with patch.object(QFileDialog, "getSaveFileName", return_value=(str(path), "")):
                experience.export_pdf(w)
            self.assertTrue(path.read_bytes().startswith(b"%PDF"))
            archive = experience.archive(w)
            path = Path(folder) / "snapshot.json"
            path.write_text(json.dumps(archive), encoding="utf-8")
            self.assertIn("最近一次复测", experience.read_archive(path)[1])
            archive["f"][1] = float("nan")
            path.write_text(json.dumps(archive), encoding="utf-8")
            with self.assertRaises(ValueError):
                experience.read_archive(path)
        w._repeat_measurement = dict(self.base, raw_db=self.base["f"] * 0)
        mask, _ = w._measurement_evidence(self.base["f"], single_position=True)
        self.assertFalse(mask[np.argmin(abs(self.base["f"] - 110))])

    def test_trial_remeasures_and_only_keeps_verified_improvement(self):
        w = self.w
        old = self.verify()
        original = w.verify_curve
        strength = w.slider_strength.value()
        pair = strength - 5, int(w.spin_spectral_strength.value())

        def capture():
            eq = w.current_eq
            return dict(self.base, raw_db=self.base["raw_db"] + eq["corr"],
                        capture_reference_db=-20 + eq["preamp"])

        with patch.object(review, "suggest", return_value=pair), patch.object(experience.Sweep, "capture", side_effect=capture):
            experience.refine(w)
            self.assertIs(w.verify_curve, original)
            self.assertEqual(self.state["eq"], old)
            with patch.object(review.Evidence, "improves", return_value=True):
                experience.refine(w)
            self.assertNotEqual(self.state["eq"], old)
            self.assertIsNot(w.verify_curve, original)
            self.assertTrue(w._verification_matches_preview())
            self.assertEqual(w.slider_strength.value(), pair[0])

    def test_blind_cancel_restores_preview_and_vote_requires_playback(self):
        w = self.w
        original = w.current_eq["text"]

        def cancel(dialog):
            self.assertTrue(all(not button.isEnabled() for button in dialog.buttons))
            dialog.vote(0)
            self.assertEqual(dialog.votes, [])
            dialog.play(0)
            self.assertNotEqual(w.current_eq["text"], original)
            dialog.reject()

        with patch.object(w, "_play"), patch.object(experience.Listening, "exec", cancel), \
             patch.object(w.btn_blind, "isEnabled", return_value=True):
            experience.listen(w)
        self.assertEqual(original, w.current_eq["text"])
        self.write.assert_not_called()

    def test_demo_snapshot_and_stale_verification(self):
        w = self.w
        self.verify()
        w.spin_low_limit.setValue(w.spin_low_limit.value() + 1)
        w._refresh_apo_ui()
        self.assertFalse(w.btn_refine.isEnabled())
        w._run_demo()
        data = experience.archive(w)
        self.assertIn("演示", data["report"])
        self.assertNotIn("最近一次复测", data["curves"])

    def test_round_trip_restores_editable_data_but_not_live_status(self):
        w = self.w
        self.verify()
        w._manual_filters = [tuning.PeakFilter(2000, -3, 1.2)]
        w._disabled_manual_filters = set(w._manual_filters)
        w.spin_presence.setValue(1.2)
        w._recompute()
        before = w.current_eq["text"]
        self.base["impulses"] = [np.eye(1, 4800)[0]]
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "测试.aeq"
            projects.save(w, path)
            w._run_demo()
            w.spin_presence.setValue(0)
            data = projects.load(path)
            projects.restore(w, data)
            self.assertEqual(w.spin_presence.value(), 1.2)
            self.assertEqual(w.current_eq["text"], before)
            self.assertEqual(w._disabled_manual_filters, set(w._manual_filters))
            self.assertTrue(w.verify_curve["historical"])
            self.assertFalse(w.btn_refine.isEnabled())
            self.assertFalse(w._level_check_passed)
            self.assertFalse(w._system_spatial_timer.isActive())
            np.testing.assert_array_equal(w.measurement["impulses"][0], self.base["impulses"][0])
            w.spin_presence.setValue(-1)
            w._recompute()
            self.assertNotEqual(before, w.current_eq["text"])
            self.write.assert_not_called()

    def test_stereo_region_project_and_invalid_file(self):
        w = self.w
        p = dict(self.base, channels=2, channel_db=np.stack([self.base["raw_db"]] * 2),
                 snr=(np.array([30, 100, 500, 2000, 10000]), np.ones(5) * 40))
        w.measurement = p
        w.measure_points = [p, dict(p), dict(p)]
        w._repeat_measurement = dict(p)
        w.mic_calibration = dict(f=np.array([20, 20000]), db=np.array([0, 1]))
        w._auto_tune(single_position=False)
        w.alignment_controls[0][0].setValue(.25)
        w.stereo_pad.set_position(20, -40)
        w.chk_spatial_experiment.setChecked(True)
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "region.aeq"
            projects.save(w, path)
            before = w.current_eq["text"]
            w._run_demo()
            w._reset_alignment()
            self.state["enabled"] = True
            projects.restore(w, projects.load(path))
            self.assertFalse(w._system_spatial_timer.isActive())
            self.assertEqual(w.current_eq["text"], before)
            self.assertEqual(len(w.measure_points), 3)
            self.assertEqual(w._channel_alignment()[0][0], .25)
            self.assertIsNotNone(w._repeat_measurement)
            self.assertFalse(w._auto_plan.single_position)
            path.write_bytes(b"invalid")
            with self.assertRaises(OSError):
                projects.load(path)
            self.write.assert_not_called()

    def test_modes_profiles_and_reset(self):
        w = self.w
        before = w.current_eq["text"]
        self.assertTrue(w.btn_dock_tone.isHidden())
        w.chk_guide.setChecked(False)
        self.assertFalse(w.btn_dock_tone.isHidden())
        self.assertEqual(before, w.current_eq["text"])
        profile = preferences.read(w)
        self.assertIsNone(preferences.learn(profile, (0, 0, 0), [0] * 6))
        learned = preferences.learn(profile, (0, 0, 0), [1, -1, 1, 1, -1, 0])
        self.assertEqual(preferences.estimate(learned, (0, 0, .5))[0], (1, -1, .5))
        learned["auto"] = True
        w._settings.setValue(preferences.key(w), json.dumps(learned))
        w._auto_tune()
        self.assertEqual(w.spin_presence.value(), -1)
        self.assertNotEqual(before, w.current_eq["text"])
        w._restore_suggestion()
        self.assertEqual(before, w.current_eq["text"])
        self.write.assert_not_called()

    def test_output_profiles_are_separate_and_recent_rounds_weigh_more(self):
        w = self.w
        history = preferences.learn(preferences.read(w), (0, 0, 0), [-1, 0, 0] * 2)
        history = preferences.learn(history, (0, 0, 0), [1, 0, 0] * 2)
        w._settings.setValue(preferences.key(w), json.dumps(history))
        self.assertGreater(preferences.estimate(preferences.read(w), (0, 0, 0))[0][0], 0)
        with patch.object(w, "_measurement_setup", return_value=((("Other", 1, None), None),)):
            self.assertFalse(preferences.read(w)["history"])
        self.assertEqual(len(preferences.read(w)["history"]), 2)

    def test_smart_three_points_never_auto_write_and_demo_is_editable(self):
        w = self.w
        w.chk_auto_apply.setChecked(True)
        with patch.object(w, "_run_apply") as write:
            for i in (1, 2):
                w._on_measure_finished(dict(self.base, extra_point=True, point_index=i))
            write.assert_not_called()
        w._run_demo()
        w._auto_tune()
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "demo.aeq"
            projects.save(w, path)
            projects.restore(w, projects.load(path))
        self.assertTrue(w.measurement["demo"])
        self.assertFalse(w.btn_apply.isEnabled())

    def test_cancel_or_external_write(self):
        w = self.w
        old = self.verify()
        strength = w.slider_strength.value()

        def interrupt():
            self.state["eq"] = dict(text="external", preamp=-2)
            raise ValueError("changed")

        with patch.object(review, "suggest", return_value=(strength - 5, int(w.spin_spectral_strength.value()))):
            with patch.object(experience.Sweep, "capture", side_effect=ValueError("cancel")):
                experience.refine(w)
            self.assertEqual(self.write.call_count, 2)
            self.assertEqual(self.state["eq"], old)
            self.assertEqual(w.slider_strength.value(), strength)
            with patch.object(experience.Sweep, "capture", side_effect=interrupt):
                experience.refine(w)
            self.assertEqual(self.write.call_count, 3)
            self.assertEqual(self.state["eq"]["text"], "external")
            self.assertEqual(w.slider_strength.value(), strength)
