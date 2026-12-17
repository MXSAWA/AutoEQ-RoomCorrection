"""无显示环境下的界面冒烟测试。"""

from __future__ import annotations

import os
import sys
import unittest
from unittest.mock import Mock, call, patch

import numpy as np

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from PySide6.QtCore import QEvent, QPoint, QPointF, QSize, Qt  # noqa: E402
from PySide6.QtGui import QMouseEvent, QPalette  # noqa: E402
from PySide6.QtTest import QTest  # noqa: E402
from PySide6.QtWidgets import QApplication, QStyle, QStyleOptionSpinBox  # noqa: E402

from room_eq.main_window import MainWindow  # noqa: E402
from room_eq.widgets import CorrectionPlot, ResponsePlot, StepSpinBox  # noqa: E402
from room_eq.window_controls import resize_hit  # noqa: E402


class TestWindowFrame(unittest.TestCase):
    def test_resize_edges_leave_caption_buttons_clickable(self):
        size = QSize(920, 560)
        for row, y in enumerate((0, 25, 559)):
            hits = [resize_hit(QPoint(x, y), size) for x in (0, 450, 919)]
            self.assertEqual(hits, ([13, 12, 14], [10, 0, 11], [16, 15, 17])[row])
        self.assertEqual(resize_hit(QPoint(900, 8), size), 0)

    def test_custom_header_removes_native_caption_but_keeps_resize_and_system_menu(self):
        window = Mock()
        window.winId.return_value = 42
        with patch("room_eq.main_window.QApplication") as app, \
             patch("room_eq.main_window.ctypes.windll", create=True) as api:
            app.platformName.return_value = "windows"
            api.user32.GetWindowLongW.return_value = 0x10C00000  # visible with WS_CAPTION
            self.assertTrue(MainWindow._extend_title_bar(window))
            window.setWindowFlag.assert_called_once_with(Qt.FramelessWindowHint, True)
            style = api.user32.SetWindowLongW.call_args.args[2]
            self.assertEqual(style, 0x100F0000)
            self.assertTrue(api.user32.SetWindowPos.call_args.args[-1] & 0x20)


class TestFrequencyPlot(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def test_hover_shows_coordinate_and_interpolated_curve(self):
        plot = ResponsePlot()
        self.addCleanup(plot.close)
        plot.resize(720, 420)
        plot.show()
        plot.set_data(np.array([0, 100, 400]), np.array([0, -4, 4]),
                      np.array([0, -4, 4]), np.array([0, 2, 2]))
        plot.set_axis_ranges(40, 1000, -15, 15)
        if self.app.platformName() == "windows":
            self.assertTrue(QTest.qWaitForWindowExposed(plot))
            QTest.qWait(100)  # Let native font metrics settle before mapping the point.
        self.app.processEvents()
        view = plot.getViewBox()
        scene_point = view.mapViewToScene(QPointF(np.log10(200), -3.4))

        def move_mouse(pos):
            # Send to the viewport directly so other windows cannot intercept the move.
            viewport = plot.viewport()
            event = QMouseEvent(QEvent.MouseMove, QPointF(pos), QPointF(viewport.mapToGlobal(pos)),
                                Qt.NoButton, Qt.NoButton, Qt.NoModifier)
            self.app.sendEvent(viewport, event)

        move_mouse(plot.mapFromScene(scene_point))
        self.assertTrue(plot.cursor_x.isVisible())
        self.assertTrue(plot.cursor_y.isVisible())
        self.assertAlmostEqual(plot.cursor_x.value(), np.log10(200), delta=0.005)
        self.assertAlmostEqual(plot.cursor_y.value(), -3.4, delta=0.15)
        self.assertIn("实测  +0.", plot.cursor_readout.text().replace("-0.", "+0."))
        self.assertIn("目标  +2.0 dB", plot.cursor_readout.text())
        move_mouse(QPoint(5, 5))
        self.assertFalse(plot.cursor_readout.isVisible())

    def test_axis_limits_reject_invalid_ranges_and_survive_gain_updates(self):
        plot = CorrectionPlot()
        self.addCleanup(plot.close)
        plot.resize(650, 360)
        plot.show()
        self.app.processEvents()
        f = np.array([40, 100, 250])
        plot.set_data(f, np.array([0, -8, 0]))
        self.assertEqual(plot.contextMenuPolicy(), Qt.CustomContextMenu)
        with self.assertRaises(ValueError):
            plot.set_axis_ranges(300, 50, -12, 3)
        with self.assertRaises(ValueError):
            plot.set_axis_ranges(50, 300, 3, -12)
        plot.set_axis_ranges(50, 300, -12, 3)
        original = plot.viewRange()
        np.testing.assert_allclose(original, [[np.log10(50), np.log10(300)], [-12, 3]])
        plot.set_data(f, np.array([0, -10, 0]))
        np.testing.assert_allclose(plot.viewRange(), original)
        plot._set_default_ranges()
        np.testing.assert_allclose(plot.viewRange(), [[np.log10(20), np.log10(20000)], [-11, 2]])


class TestTheme(unittest.TestCase):
    def test_app_theme_updates_the_native_window_scheme(self):
        from room_eq.theme import apply_theme

        app = Mock()
        app.palette.return_value = QPalette()
        apply_theme(app, "dark")
        apply_theme(app, "light")
        self.assertEqual(app.styleHints().setColorScheme.call_args_list,
                         [call(Qt.ColorScheme.Dark), call(Qt.ColorScheme.Light)])


class TestStepSpinBox(unittest.TestCase):
    def test_dark_theme_shows_arrows_and_preserves_native_stepping(self):
        from room_eq.theme import apply_theme

        app = QApplication.instance() or QApplication([])
        self.addCleanup(app.setProperty, "autoEqTheme", app.property("autoEqTheme"))
        self.addCleanup(app.setPalette, app.palette())
        self.addCleanup(app.setStyleSheet, app.styleSheet())
        apply_theme(app, "dark")
        spin = StepSpinBox()
        self.addCleanup(spin.close)
        spin.setRange(3, 30)
        spin.setValue(10)
        spin.show()
        app.processEvents()

        option = QStyleOptionSpinBox()
        spin.initStyleOption(option)
        up, down, edit = [
            spin.style().subControlRect(QStyle.CC_SpinBox, option, part, spin)
            for part in (QStyle.SC_SpinBoxUp, QStyle.SC_SpinBoxDown, QStyle.SC_SpinBoxEditField)
        ]
        self.assertLess(edit.right(), up.left())
        self.assertFalse(up.intersects(down))

        def brightest_green(rect):
            pixmap = spin.grab()
            image = pixmap.toImage()
            scale = pixmap.devicePixelRatio()
            return max(
                image.pixelColor(x, y).green()
                for y in range(round((rect.top() + 1) * scale), round(rect.bottom() * scale))
                for x in range(round((rect.left() + 1) * scale), round(rect.right() * scale))
            )

        self.assertGreaterEqual(brightest_green(up), 200)
        self.assertGreaterEqual(brightest_green(down), 200)
        QTest.mouseClick(spin, Qt.LeftButton, Qt.NoModifier, up.center())
        self.assertEqual(spin.value(), 11)
        QTest.mouseClick(spin, Qt.LeftButton, Qt.NoModifier, down.center())
        self.assertEqual(spin.value(), 10)
        spin.setValue(spin.maximum())
        self.assertTrue(105 < brightest_green(up) < 180)
        QTest.mouseClick(spin, Qt.LeftButton, Qt.NoModifier, up.center())
        self.assertEqual(spin.value(), spin.maximum())


def main() -> int:
    app = QApplication([])
    window = MainWindow()
    window._run_demo()
    app.processEvents()
    assert window.current_eq is not None
    assert window.current_eq["text"].startswith("GraphicEQ:")
    window._recompute()
    assert "Preamp:" in window.txt_eq.toPlainText()
    window._save_ref()
    assert window.ref_data is not None
    window._load_test_signal()
    assert window.audition_source is not None
    assert len(window.audition_source["data"]) > 0
    window._clear_ref()
    assert window.ref_data is None
    print("GUI_SELFTEST_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
