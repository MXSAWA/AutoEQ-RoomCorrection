"""Independent numerical and GUI regression checks for the correction tools."""
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

import numpy as np
from scipy.signal import freqz
from PySide6.QtCore import Qt
from PySide6.QtTest import QTest
from PySide6.QtWidgets import QDialog

from room_eq import curve_editor, experience, projects, review, tuning
import test_review


class TestOptimizer(unittest.TestCase):
    def test_rbj_response_matches_scipy_and_poles_are_stable(self):
        for fs in (44100, 48000, 96000):
            for fc, gain, q in ((20, 12, 20), (3000, -8, .1), (20000, 6, 1.3)):
                filt = tuning.PeakFilter(fc, gain, q)
                c = filt.coefficients(fs)
                self.assertLess(max(abs(np.roots(c[3:]))), 1)
                f = np.unique(np.r_[0, fc, fs / 2, np.geomspace(20, 20000, 2048)])
                _, h = freqz(c[:3], c[3:], worN=f, fs=fs)
                np.testing.assert_allclose(filt.response(f, fs), 20 * np.log10(abs(h)), atol=1e-6)
                np.testing.assert_allclose(filt.response([0, fc, fs / 2], fs), [0, gain, 0], atol=1e-6)

    def test_joint_polish_reduces_overlap(self):
        f = np.geomspace(40, 300, 420)
        p = tuning.PeakFilter(95, -4, 2)
        actual = tuning.PeakFilter(95, -3, 2)
        err = -actual.response(f, 48000)[None, None, :]
        result = tuning.polish_bank([p], f, 48000, err, np.zeros((1, len(f))),
                                     p.response(f, 48000)[None, :], ("all",), f > 0,
                                     np.ones_like(f), 5, 2, False)
        self.assertLess(np.linalg.norm(err + result[0].response(f, 48000)),
                        np.linalg.norm(err + p.response(f, 48000)))

    def test_measured_residual_is_routed_and_ignores_bad_bins(self):
        f = np.geomspace(40, 18000, 480)
        bump = tuning.PeakFilter(130, 3, 1).response(f, 48000)
        measured = np.array([bump, bump * 0])
        e = review.Evidence(f, f > 0, measured, measured, measured, f * 0, "实测相符")
        bank = review.residual_filters(e, 48000, 3)
        self.assertTrue(bank)
        self.assertTrue(all(p.channel == "L" and -2.5 <= p.gain < 0 for p in bank))
        self.assertTrue(np.all(tuning.combined_response(f, bank, 48000, "R") == 0))
        self.assertFalse(review.residual_filters(e, 48000, 0))
        self.assertFalse(review.residual_filters(e, 48000, 3, max_cut=0))
        e.valid = f > 1000
        self.assertFalse(review.residual_filters(e, 48000, 3))
        e.valid = f > 0
        e.observed = -measured
        e.estimated = -measured
        self.assertTrue(review.residual_filters(e, 48000, 3))
        self.assertFalse(review.residual_filters(e, 48000, 3, max_boost=0))
        e.status = "实测不符"
        self.assertFalse(review.residual_filters(e, 48000, 3))

    def test_band_report_uses_only_trusted_points(self):
        f = np.geomspace(40, 18000, 480)
        a = np.ones((2, 480))
        a[0, :20] = 100
        e = review.Evidence(f, f > 100, a, a * .5, None, f * 0, "预估")
        rows, _ = review.diagnostics(e)
        self.assertEqual(rows[0][1:], ["1.00", "0.50", "—"])
        self.assertEqual(dict((r[0], r[1]) for r in rows)["左右差异"], "0.00")


class TestEditor(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        test_review.ReviewWorkflow.setUpClass()

    def setUp(self):
        fixture = test_review.ReviewWorkflow()
        self.addCleanup(fixture.doCleanups)
        fixture.setUp()
        self.case = fixture
        self.w = fixture.w

    def test_editor_mouse_drag_undo_and_discard(self):
        w = self.w
        d = curve_editor.Editor(w, False)
        self.addCleanup(d.reject)
        d.show()
        self.case.app.processEvents()
        c = d.canvas
        a, b = c.xy(400, 4).toPoint(), c.xy(2000, -3).toPoint()
        QTest.mouseDClick(c, Qt.LeftButton, pos=a)
        self.assertEqual(len(d.nodes), 1)
        QTest.mousePress(c, Qt.LeftButton, pos=a)
        QTest.mouseMove(c, b)
        QTest.mouseRelease(c, Qt.LeftButton, pos=b)
        self.assertAlmostEqual(d.nodes[0].frequency, 2000, delta=25)
        d.back()
        self.assertAlmostEqual(d.nodes[0].frequency, 400, delta=10)
        d.forward()
        d.channel.setCurrentIndex(1)
        self.assertEqual(d.nodes[0].channel, "L")
        d.enabled.setChecked(False)
        self.assertFalse(d.active())
        d.reject()
        self.assertFalse(w._manual_filters)
        self.case.write.assert_not_called()

    def test_target_is_fitted_and_saved(self):
        w = self.w
        original = w.current_eq["text"]
        target = w.current_eq["target"].copy()
        def edit(dialog):
            dialog.add(1500, dialog.at(1500) + 3)
            return QDialog.Accepted
        with patch.object(curve_editor.Editor, "exec", edit):
            curve_editor.open_editor(w, True)
        self.assertGreater(np.max(w.current_eq["target"] - target), 2.9)
        self.assertNotEqual(original, w.current_eq["text"])
        with tempfile.TemporaryDirectory() as directory:
            file = Path(directory) / "curve.aeq"
            projects.save(w, file)
            w._target_nodes = ()
            projects.restore(w, projects.load(file))
            self.assertEqual(w._target_nodes, ((1500, 3),))
        self.case.write.assert_not_called()

    def test_failed_residual_trial_restores_manual_bank(self):
        old = self.case.verify()
        saved = self.w.verify_curve
        extra = [tuning.PeakFilter(150, -1, 1)]
        with patch.object(review, "suggest", return_value=None), \
             patch.object(review, "residual_filters", return_value=extra), \
             patch.object(experience.Sweep, "capture", side_effect=ValueError("cancel")):
            experience.refine(self.w)
        self.assertEqual(self.case.write.call_count, 2)
        self.assertEqual(self.case.state["eq"], old)
        self.assertEqual(self.w._manual_filters, [])
        self.assertIs(self.w.verify_curve, saved)
