"""Synthetic checks; no system writes or device streams."""
import io
import unittest
from unittest.mock import patch

import numpy as np
import soundfile as sf
from PySide6.QtWidgets import QDialog, QTabWidget

import test_review
from room_eq import acoustics, dsp, tuning, lab, experience, preferences, projects, audio
from tools.pilot_report import summarize


class Acoustics(unittest.TestCase):
    def test_fir_stereo_modes_and_alignment(self):
        fs = 48000
        eq = dict(centers=[20, 20000], gains=[0, 0], audition_filters=[tuning.PeakFilter(1000, 4, 1, "L")],
                  trim_db=(0, -1), delay_ms=(0, .25), polarity=(1, -1), preamp=-4)
        for mode in ("minimum", "mixed", "linear"):
            kernel = acoustics.design(eq, fs, mode)
            self.assertEqual(np.argmax(abs(kernel.samples[:, 1])), kernel.latency)
            gain = np.fft.rfft(kernel.samples, n=48000, axis=0)
            np.testing.assert_allclose(20 * np.log10(abs(gain[1000])), [4, 0], atol=.015)
            if mode == "linear":
                np.testing.assert_allclose(kernel.samples, kernel.samples[::-1], atol=1e-10)
            rendered, db = acoustics.export_kernel(kernel, fs, eq)
            self.assertLessEqual(db, -4)
            self.assertAlmostEqual(rendered.samples[rendered.latency+12, 1], -10 ** ((db-1)/20), places=5)
            x = np.zeros((4096, 2))
            x[2048] = 1
            self.assertEqual(np.argmax(abs(kernel.process(x)[:, 1])), 2048)
            pairs = dsp.prepare_audition_pair(x, fs, fs, kernel, force_stereo=True)
            self.assertEqual(np.argmax(abs(pairs[True][:, 1])), 2048)
            self.assertEqual(pairs[True].shape, x.shape)
        eq["delay_ms"] = (.26, 0)
        h, _ = acoustics.export_kernel(kernel, fs, eq)
        self.assertEqual(np.argmax(abs(h.samples[:, 0])), h.latency + 12)

    def test_impulse_reference_and_decay(self):
        x = np.zeros(48000)
        x[500] = 1
        r = acoustics.impulse_metrics(x, 48000)
        self.assertEqual(r["estimates"], [None, None])
        np.testing.assert_allclose(r["group"][1], 0, atol=1e-7)
        np.testing.assert_allclose(r["phase"][1], 0, atol=1e-7)
        x = np.random.default_rng(8).normal(size=48000) * 10 ** (-6 * np.arange(48000)/48000)
        a, b = acoustics.impulse_metrics(x, 48000)["estimates"]
        self.assertAlmostEqual(a, .5, delta=.05)
        self.assertAlmostEqual(b, .5, delta=.05)
        with self.assertRaises(ValueError):
            acoustics.impulse_metrics(np.zeros(4800), 48000)

    def test_symmetric_placement_and_invalid_coordinates(self):
        args = [4, 5, 3], [[1, 1], [3, 1]], [2, 3], 1, 1
        dist, modes, paths = acoustics.placement(*args)
        self.assertEqual(dist[0], dist[1])
        self.assertAlmostEqual(modes[0][0], 34.3)
        # Mirroring the source swaps its near and far side walls.
        np.testing.assert_allclose(paths[:, 0], paths[[1, 0, 2, 3, 4, 5], 1])
        self.assertAlmostEqual(paths[2, 0], 343 / (2 * (np.sqrt(17) - np.sqrt(5))))
        self.assertLessEqual(abs(acoustics.suggest_seat(*args, peaks=[69])), .4)
        with self.assertRaises(ValueError):
            acoustics.placement(args[0], args[1], [4, 1], 1, 1)

    def test_pilot_summary_and_duplicates(self):
        row = {"匿名编号": "secret", "指导方式": "独立", "独立完成": "是", "一致偏好": "校正",
               "第七天状态": "未回复", "首次试听分钟": "3", "可接受一次性价格元": ""}
        report = summarize([row])
        self.assertNotIn("secret", report)
        self.assertIn("独立完成　1/1", report)
        self.assertIn("第七天仍开启　0/1", report)
        with self.assertRaises(ValueError):
            summarize([row, row])


class Laboratory(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        test_review.ReviewWorkflow.setUpClass()

    def setUp(self):
        self.case = test_review.ReviewWorkflow()
        self.addCleanup(self.case.doCleanups)
        self.case.setUp()
        self.w = self.case.w

    def test_wav_export_and_preview_are_local(self):
        w = self.w
        old = w.current_eq["text"]
        w.measurement["impulses"] = [np.eye(1, 8192)[0]]
        visited = []
        def inspect(dialog):
            tabs = dialog.findChild(QTabWidget)
            visited.append(tabs.count())
            panel = tabs.widget(2)
            panel.mode.setCurrentIndex(2)
            with patch.object(lab, "save_bytes") as save:
                panel.write()
            data, rate = sf.read(io.BytesIO(save.call_args.args[-1]))
            self.assertEqual(rate, 48000)
            self.assertEqual(data.shape[1], 2)
            self.assertTrue(np.isfinite(data).all())
            panel.activate()
        with patch.object(QDialog, "exec", inspect):
            lab.open_lab(w)
        self.assertEqual(visited, [4])
        self.assertEqual(w._fir_mode, "mixed")
        self.assertEqual(w.current_eq["text"], old)
        self.case.write.assert_not_called()

    def test_project_history_is_local_and_bounded(self):
        w = self.w
        self.assertFalse(projects.recent(w))
        for i in range(10):
            projects.remember(w, f"test-{i}.aeq")
        projects.remember(w, "test-7.aeq")
        self.assertEqual(len(projects.recent(w)), 8)
        self.assertTrue(projects.recent(w)[0].endswith("test-7.aeq"))
        self.assertEqual(len(set(projects.recent(w))), 8)

    def test_fir_preparation_no_double_filtering(self):
        w = self.w
        w.audition_source = dict(id="a", kind="signal", data=np.eye(1, 4800)[0], fs=48000)
        w._fir_mode = "linear"
        with patch.object(w, "_output_samplerate", return_value=48000), \
             patch.object(audio, "resolve_device", return_value=0), \
             patch("room_eq.main_window.PrepareWorker") as worker:
            w._play(True)
            args = worker.call_args
            self.assertIsInstance(args.args[3], acoustics.Kernel)
            self.assertFalse(args.kwargs["filters"])
            self.assertTrue(args.kwargs["room_filters"])
        w.prepare_worker = None
        self.case.write.assert_not_called()

    def test_adaptive_profile_and_blind_comparison(self):
        w = self.w
        profile = dict(history=[[1, 0, None]]*3, auto=False)
        self.assertEqual(preferences.steps(profile), [.5, .5, 1])
        old_key = preferences.key(w)
        w._settings.setValue(preferences.output_key(w)+"/scene", "夜间")
        self.assertNotEqual(old_key, preferences.key(w))
        def compare(dialog):
            dialog.choose.setCurrentIndex(1)
            for _ in range(3):
                dialog.heard = {0, 1}
                dialog.vote(0 if dialog.direction == 1 else 1)
        with patch.object(experience.Listening, "exec", compare), patch.object(w.btn_blind, "isEnabled", return_value=True):
            experience.listen(w)
        self.assertEqual(w._blind_result[-1], (0, 3, 0))
        self.assertFalse(w._blind_comparison)
        self.assertFalse(preferences.read(w)["history"])
        self.case.write.assert_not_called()
