"""验证精简列表、全部列表和重新启动之间保留用户选择的 MME 接口。"""
import os
import sys
import tempfile
import unittest
import time
import numpy as np
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import patch

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from PySide6.QtWidgets import QApplication, QMessageBox, QToolButton
from PySide6.QtCore import QPoint, Qt
from PySide6.QtTest import QTest
from room_eq import audio, apo, tuning
from room_eq.main_window import MainWindow
from room_eq.workers import PrepareWorker


class MemorySettings:
    def __init__(self):
        self.values = {}

    def value(self, key, default=None):
        return self.values.get(key, default)

    def setValue(self, key, value):
        self.values[key] = value


class TestDeviceSelection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def test_splitter_drag_restores_width_and_keeps_compact_actions_reachable(self):
        from app import configure_style, configure_font

        settings = MemorySettings()
        previous_style = self.app.styleSheet()
        previous_font = self.app.font()
        previous_theme = self.app.style().objectName()
        previous_palette = self.app.palette()
        self.addCleanup(self.app.setProperty, "autoEqTheme", self.app.property("autoEqTheme"))
        self.addCleanup(self.app.setPalette, previous_palette)
        self.addCleanup(self.app.setStyleSheet, previous_style)
        self.addCleanup(self.app.setFont, previous_font)
        self.addCleanup(self.app.setStyle, previous_theme)
        configure_font(self.app)
        configure_style(self.app)
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={"installed": False}):
            window = MainWindow(settings=settings)
            self.addCleanup(window.close)
            window.show()
            self.assertTrue(window.sidebar_scroll.isHidden())
            window.btn_settings.click()
            self.app.processEvents()
            handle = window.panel_splitter.handle(1)
            start = handle.rect().center()
            original = window.panel_splitter.sizes()[0]
            QTest.mousePress(handle, Qt.LeftButton, Qt.NoModifier, start)
            QTest.mouseMove(handle, start + QPoint(100, 0))
            QTest.mouseRelease(handle, Qt.LeftButton)
            width = window.panel_splitter.sizes()[0]
            self.assertGreater(width, original + 50)
            self.assertEqual(settings.values["ui/sidebar_width"], width)
            window.close()

            reopened = MainWindow(settings=settings)
            self.addCleanup(reopened.close)
            reopened.show()
            reopened.btn_settings.click()
            self.app.processEvents()
            self.assertEqual(reopened.panel_splitter.sizes()[0], width)
            reopened.resize(reopened.minimumSize())
            reopened.btn_sweep_options.setChecked(True)
            reopened.btn_advanced.setChecked(True)
            reopened.panel_splitter.setSizes([0, 10000])
            self.app.processEvents()
            self.assertEqual(reopened.sidebar_scroll.horizontalScrollBar().maximum(), 0)

            reopened.panel_splitter.setSizes([10000, 0])
            reopened.workflow_steps["apply"].click()
            self.app.processEvents()
            bench = reopened.workbench_scroll
            self.assertEqual(bench.horizontalScrollBar().maximum(), 0)
            self.assertTrue(reopened.btn_apply.isVisible())
            self.assertTrue(reopened.btn_work_verify.isVisible())
            bench.ensureWidgetVisible(reopened.btn_work_verify)
            button_corner = reopened.btn_work_verify.rect().bottomRight()
            self.assertTrue(bench.viewport().rect().contains(
                reopened.btn_work_verify.mapTo(bench.viewport(), button_corner)
            ))
            self.assertEqual([reopened.tabs.tabText(i) for i in range(reopened.tabs.count())], [
                "调音工作台", "分析", "使用说明",
            ])
            self.assertEqual([reopened.analysis_tabs.tabText(i) for i in range(reopened.analysis_tabs.count())], [
                "响应与校正", "时域分析", "实时频谱",
            ])
            self.assertTrue(reopened.sidebar_buttons["system"].isChecked())
            reopened.sidebar_buttons["measure"].click()
            self.assertTrue(reopened.spin_duration.isVisible())
            self.assertFalse(reopened.btn_target_options.isVisible())
            reopened.workflow_steps["plan"].click()
            self.app.processEvents()
            self.assertTrue(reopened.sidebar_buttons["tuning"].isChecked())
            self.assertTrue(reopened.btn_target_options.isVisible())
            self.assertFalse(reopened.spin_tilt.isVisible())
            reopened.btn_target_options.click()
            self.assertTrue(reopened.spin_tilt.isVisible())
            tab_bar = reopened.workspace_nav
            self.assertEqual([tab_bar.tabText(i) for i in range(tab_bar.count())], ["工作台", "分析", "使用说明"])
            self.assertEqual(tab_bar.elideMode(), Qt.ElideNone)
            reopened.workflow_steps["audition"].click()
            self.assertIs(reopened.tabs.currentWidget(), bench)
            self.assertTrue(reopened.workflow_pages["audition"].isVisible())
            self.assertTrue(all(step.isVisible() for step in reopened.workflow_steps.values()))
            self.assertEqual(bench.horizontalScrollBar().maximum(), 0)
            self.assertEqual(tab_bar.currentIndex(), 0)
            QTest.mouseClick(tab_bar, Qt.LeftButton, pos=tab_bar.tabRect(1).center())
            QTest.mouseClick(tab_bar, Qt.LeftButton, pos=tab_bar.tabRect(0).center())
            self.assertIs(reopened.tabs.currentWidget(), bench)
            self.assertTrue(reopened.workflow_steps["audition"].isChecked())
            reopened.btn_finish_audition.click()
            self.assertTrue(reopened.workflow_steps["apply"].isChecked())
            self.assertIsNone(reopened._reviewed_preview)
            reopened.eq_badge.setMinimumWidth(450)
            QTest.qWait(20)
            self.assertGreater(reopened.btn_settings.geometry().top(), tab_bar.geometry().bottom())
            for index, page in ((1, reopened.analysis_tabs), (2, reopened.help_page), (0, bench)):
                QTest.mouseClick(tab_bar, Qt.LeftButton, pos=tab_bar.tabRect(index).center())
                self.app.processEvents()
                self.assertIs(reopened.tabs.currentWidget(), page)
                self.assertTrue(all(tab_bar.rect().contains(tab_bar.tabRect(i)) for i in range(tab_bar.count())))
                self.assertFalse(any(button.isVisible() for button in tab_bar.findChildren(QToolButton)))
            self.assertFalse(tab_bar.usesScrollButtons())
            reopened.eq_badge.setMinimumWidth(0)
            QTest.qWait(20)
            self.assertGreater(reopened.btn_settings.geometry().left(), tab_bar.geometry().right())
            with patch.object(reopened.update_dialog, "raise_"), patch.object(reopened.update_dialog, "activateWindow"):
                reopened.btn_updates.click()
            self.assertTrue(reopened.update_dialog.isVisible())
            self.assertIs(reopened.tabs.currentWidget(), bench)
            reopened.update_dialog.hide()

            reopened._show_analysis(reopened.response_scroll)
            self.app.processEvents()
            splitter = reopened.response_splitter
            for plot in (reopened.plot_resp, reopened.plot_corr):
                self.assertTrue(splitter.rect().contains(plot.mapTo(splitter, plot.rect().bottomRight())))
            response = reopened.response_scroll
            axis_center = reopened.plot_corr.getAxis("bottom").sceneBoundingRect().center()
            axis_point = reopened.plot_corr.mapFromScene(axis_center)
            content_point = reopened.plot_corr.mapTo(response.widget(), axis_point)
            response.ensureVisible(content_point.x(), content_point.y(), 0, 10)
            viewport = response.viewport()
            visible_axis = reopened.plot_corr.mapTo(viewport, axis_point)
            self.assertTrue(viewport.rect().contains(visible_axis), (viewport.rect(), visible_axis))

    def test_preview_theme_switch_keeps_curves_and_ranges_and_persists_choice(self):
        from room_eq.theme import THEMES

        settings = MemorySettings()
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=settings)
            self.addCleanup(window.close)
            self.assertEqual(self.app.property("autoEqTheme"), "dark")
            self.assertEqual(window.btn_theme.text(), "浅色")
            window._run_demo()
            window._show_analysis(window.response_scroll)
            plot = window.plot_resp
            plot.set_axis_ranges(45, 1500, -10, 12)
            ranges = plot.viewRange()
            measured = plot.smooth.getData()[1].copy()
            window.btn_theme.click()
            self.assertEqual(settings.value("ui/theme"), "light")
            self.assertEqual(plot.smooth.opts["pen"].color().name(), THEMES["light"]["smooth"])
            np.testing.assert_array_equal(plot.smooth.getData()[1], measured)
            self.assertEqual(plot.viewRange(), ranges)
            self.assertIs(window.tabs.currentWidget(), window.analysis_tabs)
            reopened = MainWindow(settings=settings)
            self.addCleanup(reopened.close)
            self.assertEqual(reopened.btn_theme.text(), "深色")
            reopened.btn_theme.click()
            self.assertEqual(settings.value("ui/theme"), "dark")
            self.assertEqual(reopened.plot_resp.smooth.opts["pen"].color().name(), THEMES["dark"]["smooth"])

    def test_workbench_recommends_next_action_and_opens_the_correct_pages(self):
        devices = [{"name": "Test audio", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 1}]
        hosts = [{"name": "Windows WASAPI"}]
        state = {"installed": True, "attached": 1, "enabled": False}
        with patch.object(audio, "list_devices", return_value=(devices, hosts)), \
             patch.object(audio, "default_pair", return_value=(0, 0)), \
             patch.object(apo, "read_state", return_value=state), \
             patch.object(apo, "match_endpoint", return_value={"eapo": True}), \
             patch.object(apo, "helper_ready", return_value=True):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            self.assertEqual(window.btn_work_next.text(), "测主听位")
            with patch.object(QMessageBox, "question", return_value=QMessageBox.Ok), \
                 patch.object(window, "_begin_measure") as begin:
                window.btn_work_next.click()
                self.assertEqual(begin.call_args.args[0]["point_index"], 0)
            f = np.geomspace(20, 20000, 2400)
            peak = 12 * np.exp(-0.5 * (np.log2(f / 110) / 0.15) ** 2)
            point = {
                "f": f, "raw_db": peak, "clip": 0.3, "fs": 48000,
                "f0": 20, "f1": 20000, "setup": window._measurement_setup(),
            }
            window.measurement = point
            window.measure_points = [point]
            window._recompute()
            self.assertEqual(window.btn_work_next.text(), "仅主听位调音")
            self.assertEqual(window.btn_auto_tune.text(), "仅主听位调音")
            with patch.object(QMessageBox, "question", return_value=QMessageBox.Ok), \
                 patch.object(window, "_begin_measure") as begin:
                window.btn_work_add.click()
                self.assertEqual(begin.call_args.args[0]["point_index"], 1)
            window.measure_points.append(dict(point))
            window._recompute()
            self.assertEqual(window.btn_work_add.text(), "测右侧测点")
            self.assertEqual(window.btn_work_next.text(), "仅主听位调音")
            window.measure_points.append(dict(point))
            window._recompute()
            self.assertEqual(window.btn_work_next.text(), "一键智能调音")
            window.btn_single_tune.click()
            self.assertTrue(window._auto_plan.single_position)
            self.assertEqual(window.lbl_plan_phase.text(), "单点全频预览")
            window.btn_auto_tune.click()
            self.assertTrue(window.workflow_steps["plan"].isChecked())
            self.assertTrue(window.sidebar_buttons["tuning"].isChecked())
            self.assertEqual(window.lbl_plan_phase.text(), "多点预览")
            self.assertIsNotNone(window.plan_overview.prediction)
            self.assertIn("高频 EQ", window.lbl_plan_metrics.text())
            self.assertEqual(window.btn_work_next.text(), "前往 A/B 试听")
            window.btn_work_next.click()
            self.assertIs(window.tabs.currentWidget(), window.workbench_scroll)
            self.assertEqual([name for name, step in window.workflow_steps.items() if step.isChecked()], ["audition"])
            self.assertFalse(window.workflow_pages["audition"].isHidden())
            window.workflow_steps["apply"].click()
            self.assertEqual(window.tabs.currentWidget(), window.workbench_scroll)
            self.assertTrue(window.workflow_steps["apply"].isChecked())
            self.assertEqual(window.btn_work_next.text(), "应用到系统")
            self.assertTrue(window.work_next_card.isHidden())
            self.assertFalse(window.btn_apply.isHidden())

            window.spin_tone_high.setValue(-2)
            window._recompute_pending()
            self.assertEqual(window.btn_work_next.text(), "前往 A/B 试听")
            window.btn_work_next.click()
            window.btn_finish_audition.click()
            eq = window.current_eq
            state.update(enabled=True, eq={"text": eq["text"], "preamp": eq["preamp"]})
            window._update_apo_status()
            self.assertFalse(window.btn_apply.isEnabled())
            self.assertEqual(window.btn_apply.text(), "已应用到系统")
            self.assertEqual(window.btn_work_next.text(), "复测已应用 EQ")
            self.assertFalse(window.btn_work_verify.isHidden())
            with patch.object(window, "_report_verification"):
                window._verify_eq = state["eq"]
                window._finish_verify_measure(point)
            self.assertEqual(window.lbl_plan_phase.text(), "已应用并复测")
            self.assertIsNotNone(window.plan_overview.verification)
            self.assertEqual(window.btn_work_next.text(), "查看复测对照")
            self.assertFalse(window.btn_work_verify_result.isHidden())
            window.btn_work_next.click()
            self.assertIs(window.tabs.currentWidget(), window.analysis_tabs)
            self.assertIs(window.analysis_tabs.currentWidget(), window.response_scroll)
            legend = window.plot_resp.plotItem.legend
            self.assertEqual(legend.getLabel(window.plot_resp.verify).text, "复测（当前方案）")
            window.spin_tone_high.setValue(-1)
            window._recompute_pending()
            self.assertIsNone(window.plan_overview.verification)
            self.assertEqual(legend.getLabel(window.plot_resp.verify).text, "复测（当时方案）")
            window.slider_level.setValue(window.slider_level.value() - 1)
            self.assertEqual(window.btn_work_next.text(), "重测主听位")
            self.assertEqual(window.point_cards[0][1].text(), "旧设置")
            self.assertFalse(window.btn_work_verify.isEnabled())

    def test_response_follows_latest_accepted_sweep_and_single_point_is_auditionable(self):
        devices = [{"name": "Test audio", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 1}]
        state = {"installed": True, "attached": 1, "enabled": False}
        with patch.object(audio, "list_devices", return_value=(devices, [{"name": "Windows WASAPI"}])), \
             patch.object(audio, "default_pair", return_value=(0, 0)), \
             patch.object(apo, "read_state", return_value=state), \
             patch.object(apo, "match_endpoint", return_value={"eapo": True}), \
             patch.object(apo, "helper_ready", return_value=True):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            f = np.geomspace(20, 20000, 2000)
            peak = 12 * np.exp(-0.5 * (np.log2(f / 110) / 0.15) ** 2)
            dip = -9 * np.exp(-0.5 * (np.log2(f / 8800) / 0.32) ** 2)
            main = {"f": f, "raw_db": peak + dip, "clip": 0.3, "fs": 48000, "channels": 1,
                    "f0": 20, "f1": 20000, "setup": window._measurement_setup()}
            window._on_measure_finished(main)
            self.assertEqual(window.cb_response_point.currentText(), "主听位（最新）")
            first_curve = window.plot_resp.smooth.getData()[1].copy()
            self.assertEqual(window.btn_work_next.text(), "仅主听位调音")
            window.btn_work_next.click()
            self.assertTrue(window._auto_plan.single_position)
            self.assertTrue(window.current_eq["room_filters"])
            self.assertIn("麦克风未校准", window.lbl_single_fit_note.text())
            self.assertFalse(window.lbl_single_fit_note.isHidden())
            self.assertTrue(any(p.frequency >= 5000 and p.gain >= 4 for p in window.current_eq["spectral_filters"]))
            self.assertLess(window.current_eq["preamp"], -3)
            self.assertEqual(window.btn_work_next.text(), "前往 A/B 试听")
            window.btn_work_next.click()
            window.btn_finish_audition.click()
            self.assertEqual(window.btn_work_next.text(), "应用到系统")
            self.assertTrue(window.btn_apply.isEnabled())

            left = dict(main, raw_db=-peak, extra_point=True, point_index=1)
            window._on_measure_finished(left)
            self.assertIs(window.measurement, main)
            self.assertEqual(window.cb_response_point.currentText(), "左侧测点（最新）")
            self.assertIn("左侧测点", window.lbl_response_title.text())
            self.assertGreater(np.max(np.abs(window.plot_resp.smooth.getData()[1] - first_curve)), 5)
            self.assertIsNone(window.plot_resp.plotItem.legend.getLabel(window.plot_resp.prediction))
            window._save_ref()
            self.assertEqual(window.ref_data["name"], "左侧测点")
            window.cb_response_point.setCurrentIndex(window.cb_response_point.findData(0))
            np.testing.assert_allclose(window.plot_resp.smooth.getData()[1], first_curve)
            window._recompute()
            self.assertEqual(window.cb_response_point.currentData(), 0)
            window._on_measure_finished(dict(main, raw_db=peak / 2, repeat_primary=True))
            self.assertEqual(window.cb_response_point.currentText(), "主听位原位复测（最新）")
            self.assertIs(window.measurement, main)
            window._on_measure_finished(dict(main, raw_db=peak / 3, clip=1.0))
            self.assertEqual(window.cb_response_point.currentData(), "repeat")
            window._on_measure_finished(dict(main, raw_db=peak / 3))
            self.assertEqual(window.cb_response_point.currentText(), "主听位（最新）")
            self.assertEqual(window.cb_response_point.count(), 1)

    def test_main_seat_applies_measured_delay_and_can_add_trim_and_polarity(self):
        device = {"name": "Stereo test", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 1}
        with patch.object(audio, "list_devices", return_value=([device], [{"name": "Windows WASAPI"}])), \
             patch.object(audio, "default_pair", return_value=(0, 0)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            f = np.geomspace(20, 20000, 1600)
            baseline = np.zeros_like(f)
            window._on_measure_finished({
                "f": f, "fs": 48000, "f0": 20, "f1": 20000, "raw_db": baseline,
                "channel_db": (baseline + 3, baseline), "arrival_difference_ms": .731,
                "channels": 2, "clip": .25, "setup": window._measurement_setup(),
            })
            window.btn_work_next.click()
            self.assertEqual(window.current_eq["delay_ms"], (.73, 0))
            self.assertEqual(tuning.parse_delay_ms(window.current_eq["text"]), (.73, 0))
            self.assertIn("左 0.73 ms", window.lbl_single_fit_note.text())
            window.btn_match_stereo_level.click()
            self.assertEqual(window.current_eq["trim_db"], (-3, 0))
            window.alignment_controls[1][2].setChecked(True)
            window._recompute_pending()
            self.assertEqual(tuning.parse_polarity(window.current_eq["text"]), (1, -1))
            window.chk_auto_alignment.setChecked(False)
            window.alignment_controls[0][0].setValue(.42)
            window.btn_auto_tune.click()
            self.assertEqual(window.current_eq["delay_ms"], (.42, 0))

    def test_workbench_separates_microphone_position_from_sweep_channel(self):
        devices = [{
            "name": "Test audio", "hostapi": 0,
            "max_output_channels": 2, "max_input_channels": 1,
        }]
        hosts = [{"name": "Windows WASAPI"}]
        with patch.object(audio, "list_devices", return_value=(devices, hosts)), \
             patch.object(audio, "default_pair", return_value=(0, 0)), \
             patch.object(apo, "read_state", return_value={"installed": False}), \
             patch.object(apo, "helper_ready", return_value=False):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            first_point = {"setup": window._measurement_setup(), "channels": 2}
            window.measurement = first_point
            window.measure_points = [first_point]
            window._refresh_apo_ui()
            self.assertEqual(window.btn_work_add.text(), "测左侧测点")
            self.assertEqual(window.point_cards[0][1].text(), "已完成")
            with patch.object(QMessageBox, "question", return_value=QMessageBox.Ok) as prompt, \
                 patch.object(window, "_begin_measure") as begin:
                window.btn_work_add.click()
                self.assertIn("向左移", prompt.call_args.args[2])
                params = begin.call_args.args[0]
            self.assertEqual(params["point_index"], 1)
            window._active_measurement = params
            window._set_measuring(True)
            window._on_sweep_started(1, 2)
            self.assertIn("左侧测点", window.lbl_work_activity.text())
            self.assertIn("右声道（2/2）", window.lbl_work_activity.text())
            self.assertEqual(window.point_cards[1][0].property("state"), "active")
            window._on_measure_progress(73)
            self.assertEqual(window.work_progress.value(), 73)
            with patch.object(window, "_restore_previous_eq"):
                window._on_measure_finished({"point_index": 1, "extra_point": True, "clip": 0.001, "channels": 2})
            self.assertEqual(window.btn_work_add.text(), "测左侧测点")
            window.measure_points.append({"point_index": 1})
            window._refresh_apo_ui()
            self.assertEqual(window.btn_work_add.text(), "测右侧测点")
            self.assertEqual(window.point_cards[1][1].text(), "已完成")

    def test_standalone_level_check_reports_each_channel_without_replacing_points(self):
        devices = [{"name": "Test audio", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 1}]
        with patch.object(audio, "list_devices", return_value=(devices, [{"name": "Windows WASAPI"}])), \
             patch.object(audio, "default_pair", return_value=(0, 0)), \
             patch.object(apo, "read_state", return_value={"installed": False}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            point = {"setup": window._measurement_setup(), "channels": 2}
            window.measurement = point
            window.measure_points = [point]
            with patch.object(window, "_begin_measure") as begin:
                window.btn_check_level.click()
                params = begin.call_args.args[0]
            self.assertTrue(params["check_only"])
            window._active_measurement = params
            window._set_measuring(True)
            self.assertFalse(window.btn_check_level.isEnabled())
            window._on_level_check_started(1, 2)
            self.assertIn("右声道（2/2）", window.lbl_sweep_phase.text())
            window._on_level_check_ready({
                "passed": False,
                "readings": [
                    {"peak": 0.1, "noise_rms": 0.0001, "issue": ""},
                    {"peak": 0.001, "noise_rms": 0.001, "issue": "weak"},
                ],
            })
            self.assertFalse(window._measuring)
            self.assertEqual(window.measure_points, [point])
            self.assertIn("左 · 峰值 -20.0", window.lbl_level_check_status.text())
            self.assertIn("右 · 峰值 -60.0", window.lbl_level_check_status.text())
            self.assertIn("信号过弱", window.lbl_level_check_status.text())
            window.slider_level.setValue(55)
            self.assertFalse(window.lbl_level_check_status.text())

    def test_passed_level_check_is_reused_until_settings_or_recording_quality_change(self):
        devices = [{"name": "Test audio", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 1}]
        with patch.object(audio, "list_devices", return_value=(devices, [{"name": "Windows WASAPI"}])), \
             patch.object(audio, "default_pair", return_value=(0, 0)), \
             patch.object(apo, "read_state", return_value={"installed": False}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            self.assertFalse(window._capture_settings()["skip_level_check"])
            with patch.object(window, "_begin_measure") as begin:
                window.btn_check_level.click()
                window._active_measurement = begin.call_args.args[0]
            window._set_measuring(True)
            window._on_level_check_ready({
                "passed": True, "readings": [{"peak": 0.1, "noise_rms": 0.0001, "issue": ""}] * 2,
            })
            self.assertTrue(window._capture_settings()["skip_level_check"])
            self.assertEqual(window.btn_check_level.text(), "重查电平")
            with patch.object(QMessageBox, "question", return_value=QMessageBox.Ok) as question, \
                 patch.object(window, "_begin_measure") as begin:
                window.btn_work_next.click()
                self.assertTrue(begin.call_args.args[0]["skip_level_check"])
                self.assertIn("直接开始", question.call_args.args[2])
            point = {"setup": window._measurement_setup(), "channels": 2}
            window.measurement = point
            window.measure_points = [point]
            previous_verify = {"applied_eq_text": "Previous"}
            window.verify_curve = previous_verify
            window._on_measure_finished({"clip": 1.0, "point_index": 0})
            self.assertIs(window.measurement, point)
            self.assertIs(window.verify_curve, previous_verify)
            self.assertFalse(window._capture_settings()["skip_level_check"])
            self.assertIn("录音削波", window.lbl_level_check_status.text())
            window.slider_level.setValue(45)
            self.assertFalse(window.lbl_level_check_status.text())

    def test_mme_selection_survives_compact_refresh_and_restart(self):
        devices = [
            {"name": "Speakers", "hostapi": 1, "max_output_channels": 2, "max_input_channels": 0},
            {"name": "USB mic", "hostapi": 0, "max_output_channels": 0, "max_input_channels": 1},
            {"name": "USB mic", "hostapi": 1, "max_output_channels": 0, "max_input_channels": 1},
        ]
        hosts = [{"name": "MME"}, {"name": "Windows WASAPI"}]
        settings = MemorySettings()
        with ExitStack() as stack:
            stack.enter_context(patch.object(audio, "list_devices", return_value=(devices, hosts)))
            stack.enter_context(patch.object(audio, "default_pair", return_value=(0, 2)))
            stack.enter_context(patch.object(apo, "read_state", return_value={"installed": False}))
            stack.enter_context(patch.object(apo, "helper_ready", return_value=False))
            window = MainWindow(settings=settings)
            self.addCleanup(window.close)
            self.assertEqual(settings.values, {})  # 枚举设备不能覆盖用户偏好。
            window.cb_in.setCurrentIndex(window.cb_in.findData(1))
            self.assertIn("兼容 MME", window.cb_in.currentText())
            window.chk_all_devices.setChecked(True)
            window.chk_all_devices.setChecked(False)
            window._refresh_devices()
            self.assertEqual(window._sel_in(), 1)
            reopened = MainWindow(settings=settings)
            self.addCleanup(reopened.close)
            self.assertEqual(reopened._sel_in(), 1)

    def test_listening_defaults_preview_and_bad_measurement_gate(self):
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={"installed": True}), \
             patch.object(apo, "helper_ready", return_value=False), \
             patch.object(apo, "apply_correction") as apply:
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            self.assertFalse(window.chk_auto_apply.isChecked())
            self.assertEqual(window.slider_strength.value(), 0)
            self.assertEqual(window.spin_high_limit.value(), 300)
            self.assertIsNone(window.measurement)
            self.assertEqual(window.cb_bass_target.currentText(), "保留实测低频")
            self.assertEqual(window.spin_bass.value(), 0)
            self.assertTrue(window.btn_work_response.isEnabled())
            window.btn_work_response.click()
            self.assertIs(window.tabs.currentWidget(), window.analysis_tabs)
            self.assertIs(window.analysis_tabs.currentWidget(), window.response_scroll)
            log_f, target = window.plot_resp.target.getData()
            low, mid, high = np.interp(np.log10([80, 1000, 10000]), log_f, target)
            self.assertAlmostEqual(low, 1.82, places=2)
            self.assertAlmostEqual(mid, 0, places=3)
            self.assertAlmostEqual(high, -0.87, places=2)
            self.assertIsNone(window.current_eq)
            self.assertEqual(window.spin_tone_high.value(), 0)
            window.cb_bass_target.setCurrentIndex(2)
            self.assertEqual(window.spin_bass.value(), 1.5)
            window._update_timer.stop()
            window._recompute()
            self.assertIsNone(window.current_eq)
            _, raised_target = window.plot_resp.target.getData()
            self.assertGreater(np.interp(np.log10(80), log_f, raised_target), low + 1)
            window.spin_bass.setValue(2.0)
            self.assertEqual(window.cb_bass_target.currentText(), "自定义")
            window.spin_tone_high.setValue(0)
            window._update_timer.stop()
            window._recompute()
            self.assertIsNone(window.current_eq)
            window.spin_tone_high.setValue(-2)
            window._update_timer.stop()
            window._run_demo()
            self.assertFalse(window.btn_apply.isEnabled())
            self.assertFalse(window.btn_export.isEnabled())
            self.assertEqual(window.btn_work_demo.text(), "退出演示")
            eq = window.current_eq
            self.assertLess(np.interp(10000, eq["f"], eq["corr"]), -1.2)
            self.assertNotIn("Filter:", eq["text"])
            window.spin_tone_low.setValue(2.5)
            window._update_timer.stop()
            window._recompute()
            eq = window.current_eq
            self.assertGreater(np.interp(140, eq["f"], eq["corr"]), 1.5)
            self.assertLessEqual(eq["preamp"], -1.5)
            window.spin_tone_low.setValue(0)
            window.spin_tone_high.setValue(0)
            window.slider_strength.setValue(0)
            window._update_timer.stop()
            window._recompute()
            self.assertTrue((window.current_eq["corr"] == 0).all())
            window.measurement["clip"] = 1.0
            window._recompute()
            self.assertFalse(window.btn_apply.isEnabled())
            apply.assert_not_called()

    def test_apply_and_verify_are_gated_to_the_current_output_and_valid_baseline(self):
        devices = [{"name": name, "hostapi": 0, "max_output_channels": 2, "max_input_channels": 1}
                   for name in ("Test output", "Unmounted")]
        hosts = [{"name": "Windows WASAPI"}]
        saved = {"text": "GraphicEQ: 20 0; 10000 -2", "preamp": 0}
        state = {"installed": True, "attached": 1, "applied": True, "enabled": True, "eq": saved}
        with patch.object(audio, "list_devices", return_value=(devices, hosts)), \
             patch.object(audio, "default_pair", return_value=(0, 0)), \
             patch.object(apo, "read_state", return_value=state), \
             patch.object(apo, "match_endpoint", side_effect=lambda name: {"eapo": name == "Test output"}), \
             patch.object(apo, "helper_ready", return_value=True):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            window.spin_tone_high.setValue(-2)
            window._update_timer.stop()
            window._recompute()
            self.assertTrue(window.btn_apply.isEnabled())
            self.assertFalse(window.btn_work_verify.isEnabled())
            point = {"clip": 0.2, "setup": window._measurement_setup()}
            window.measurement = point
            window.measure_points = [point]
            window._refresh_apo_ui()
            self.assertTrue(window.btn_work_verify.isEnabled())
            with patch.object(QMessageBox, "warning"), patch.object(window, "_report_verification") as verify:
                window._finish_verify_measure({"clip": 0.001})
                verify.assert_not_called()
            window.cb_out.setCurrentIndex(1)
            self.assertFalse(window.btn_apply.isEnabled())
            self.assertFalse(window.btn_work_verify.isEnabled())
            self.assertTrue(window.btn_toggle.isEnabled())
            self.assertTrue(window.btn_audition_bypass_system.isEnabled())
            with patch.object(window, "_run_apply") as apply:
                window.btn_audition_bypass_system.click()
                apply.assert_called_once_with(enabled=False, auto=True, eq=saved)
                state["enabled"] = False
                window._bypass_audition_system_eq()
                self.assertEqual(apply.call_count, 1)
                self.assertTrue(window.btn_audition_bypass_system.isHidden())

    def test_room_tuning_requires_three_points_and_preview_can_bypass_each_filter(self):
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={"installed": True}), \
             patch.object(apo, "helper_ready", return_value=True):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            window.spin_tone_high.setValue(0)
            f = np.geomspace(20, 20000, 2000)
            measured = 12 * np.exp(-0.5 * (np.log2(f / 110) / 0.15) ** 2)
            point = {"f": f, "raw_db": measured, "clip": 0.3, "fs": 48000}
            window.measurement = point
            window.measure_points = [point] * 2
            window._recompute()
            self.assertFalse(window.btn_try_room.isEnabled())
            window.measure_points.append(point)
            window._recompute()
            self.assertGreater(window.room_filter_table.rowCount(), 0)
            window.resize(920, 560)
            window.show()
            window.btn_work_response.click()
            self.app.processEvents()
            self.assertTrue(window.room_filter_table.isHidden())
            window.btn_filter_details.click()
            self.app.processEvents()
            self.assertFalse(window.room_filter_table.isHidden())
            self.assertGreater(window.room_filter_table.height(), 45)
            self.assertFalse(window.room_filter_table.visibleRegion().isEmpty())
            self.assertNotIn("Filter:", window.current_eq["text"])
            window.btn_try_room.click()
            window._update_timer.stop()
            window._recompute()
            self.assertIn("Filter: ON PK", window.current_eq["text"])
            self.assertLess(np.interp(110, f, window.current_eq["corr"]), -2)
            item = window.room_filter_table.item(0, 0)
            item.setCheckState(Qt.Unchecked)
            window._update_timer.stop()
            window._recompute()
            self.assertNotIn("Filter:", window.current_eq["text"])

    def test_auto_tune_sets_controls_from_measurements_without_system_apply(self):
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            self.assertFalse(window.btn_auto_tune.isEnabled())
            f = np.geomspace(20, 20000, 2400)
            peak = 12 * np.exp(-0.5 * (np.log2(f / 110) / 0.15) ** 2)
            point = {"f": f, "raw_db": peak, "clip": 0.3, "fs": 48000}
            window.measurement = point
            window.measure_points = [point]
            window._recompute()
            self.assertTrue(window.btn_auto_tune.isEnabled())
            with patch.object(window, "_run_apply") as apply:
                window.btn_auto_tune.click()
                self.assertTrue(window._auto_plan.single_position)
                self.assertGreater(window.slider_strength.value(), 0)
                self.assertTrue(window.current_eq["room_filters"])
                room = window.current_eq["room_filters"]
                self.assertTrue(all(-8 <= p.gain <= 5 for p in room))
                self.assertTrue(any(p.gain < -5 for p in room))
                window.measure_points.extend([point, point])
                window._recompute()
                self.assertIsNone(window._auto_plan)
                window.btn_auto_tune.click()
                apply.assert_not_called()
            self.assertEqual(window.cb_bass_target.currentText(), "自定义")
            self.assertFalse(window._auto_plan.single_position)
            self.assertAlmostEqual(window.spin_tilt.value(), window._auto_plan.tilt)
            self.assertAlmostEqual(window.spin_bass.value(), window._auto_plan.bass)
            self.assertEqual(window.spin_treble_start.value(), 3000)
            self.assertIn("3 kHz 起降", window.lbl_auto_plan.text())
            self.assertEqual(window.spin_tone_high.value(), 0)
            self.assertEqual(window.spin_maxboost.value(), 4)
            self.assertIn("3 个测点等权", window.lbl_single_fit_note.text())
            self.assertIn("麦克风未校准", window.lbl_single_fit_note.text())
            self.assertIn("区域目标偏差", window.lbl_plan_metrics.text())
            self.assertEqual(window.slider_strength.value(), window._auto_plan.room_strength)
            self.assertGreater(window.slider_strength.value(), 0)
            self.assertLess(np.interp(110, f, window.current_eq["corr"]), -2)
            self.assertLessEqual(np.max(window.current_eq["gains"]), 0)
            self.assertLessEqual(window.current_eq["preamp"], 0)
            self.assertIn("正在预览智能建议", window.lbl_sidebar_plan.text())
            self.assertIn("非峰值低频", window.lbl_bass_outcome.text())
            self.assertFalse(window.btn_advanced.isChecked())
            self.assertFalse(window.btn_tone_options.isChecked())
            window.spin_bass_fc.setValue(220)
            window._update_timer.stop()
            window._recompute()
            self.assertIn("低频架转折", window.lbl_sidebar_plan.text())
            self.assertIn("智能建议", window.spin_bass_fc.toolTip())
            window.btn_restore_suggestion.click()
            self.assertEqual(window.spin_bass_fc.value(), window._auto_plan.bass_fc)
            self.assertTrue(window.btn_restore_suggestion.isHidden())

    def test_full_range_filters_are_reported_and_can_be_bypassed_without_room_gain_changes(self):
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            f = np.geomspace(20, 20000, 2400)
            low = 10 * np.exp(-0.5 * (np.log2(f / 110) / 0.15) ** 2)
            upper = 5 * np.exp(-0.5 * (np.log2(f / 4200) / 0.16) ** 2)
            treble = 5 * np.exp(-0.5 * (np.log2(f / 12500) / 0.28) ** 2)
            point = {"f": f, "raw_db": low + upper + treble, "clip": 0.3, "fs": 48000}
            window.mic_calibration = {"f": f, "db": np.zeros_like(f)}
            window.measurement = point
            window.measure_points = [point] * 3
            self.assertTrue(window._auto_tune())
            eq = window.current_eq
            self.assertTrue(any(p.frequency > 10000 for p in eq["spectral_filters"]))
            self.assertIn("中高频校正", window.lbl_auto_plan.text())
            self.assertEqual(window.spin_spectral_strength.value(), 100)
            self.assertEqual(window.spin_tone_high.value(), 0)
            for filt in eq["spectral_filters"]:
                self.assertIn(filt, eq["audition_filters"])
                self.assertNotIn(filt, eq["room_filters"])
                self.assertIn(filt, tuning.parse_filters(eq["text"]))
            high_filter = max(eq["spectral_filters"], key=lambda p: p.frequency)
            self.assertIn(f"{high_filter.frequency / 1000:.2f} kHz", window.lbl_auto_upper.text())
            row = len(eq["room_filters"])
            window.room_filter_table.item(row, 0).setCheckState(Qt.Unchecked)
            window._recompute()
            self.assertEqual(window.current_eq["spectral_filters"], eq["spectral_filters"][1:])
            window.spin_spectral_strength.setValue(0)
            window._recompute()
            self.assertEqual(window.current_eq["spectral_filters"], [])
            self.assertEqual(window.current_eq["room_filters"], eq["room_filters"])
            self.assertIn("中高频校正比例", window.lbl_sidebar_plan.text())

    def test_auto_broad_boost_reaches_configuration_and_can_be_bypassed(self):
        from room_eq import dsp

        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            f = np.geomspace(20, 20000, 3200)
            natural = dsp.target_curve_db(f, -0.7, 3)
            broad = 4.5 * np.exp(-0.5 * (np.log2(f / 153) / 0.44) ** 2)
            response = natural - broad
            point = {"f": f, "raw_db": response, "channel_db": [response, response], "clip": 0.3, "fs": 48000}
            window.measurement = point
            window.measure_points = [point] * 3
            window._recompute()
            window.btn_auto_tune.click()

            boosts = [filt for filt in window.current_eq["room_filters"] if filt.gain > 0]
            self.assertTrue(boosts)
            for boost in boosts:
                self.assertIn(boost.apo_line(), window.current_eq["text"])
            self.assertLessEqual(window.current_eq["preamp"], -np.max(window.current_eq["corr"]))
            self.assertGreater(np.interp(153, f, window.current_eq["corr"]), 2)
            self.assertIn("多数测点", window.room_filter_table.item(0, 2).toolTip())

            window.spin_maxboost.setValue(0)
            window._update_timer.stop()
            window._recompute()
            self.assertFalse(any(filt.gain > 0 for filt in window.current_eq["room_filters"]))

            window.spin_maxboost.setValue(1)
            window._update_timer.stop()
            window._recompute()
            limited = window.current_eq["room_filters"]
            self.assertTrue(any(filt.gain > 0 for filt in limited))
            self.assertTrue(all(filt.gain <= 1 for filt in limited))

            window.room_filter_table.item(0, 0).setCheckState(Qt.Unchecked)
            window._update_timer.stop()
            window._recompute()
            self.assertNotIn(limited[0], window.current_eq["room_filters"])

    def test_repeated_main_position_preserves_other_points_and_masks_unstable_peak(self):
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            f = np.geomspace(20, 20000, 1600)
            peak = 11 * np.exp(-0.5 * (np.log2(f / 110) / 0.13) ** 2)
            point = {"f": f, "raw_db": peak, "clip": 0.3, "fs": 48000, "channels": 1, "f0": 20, "f1": 20000}
            window.measurement = point
            window.measure_points = [point] * 3
            window._recompute()
            window.btn_auto_tune.click()
            self.assertTrue(window.current_eq["filters"])
            repeated = dict(point, repeat_primary=True, raw_db=np.zeros_like(peak))
            window._on_measure_finished(repeated)
            self.assertEqual(len(window.measure_points), 3)
            self.assertIs(window.measurement, point)
            self.assertIn("主听位重复差", window.lbl_bass_outcome.text())
            self.assertIsNone(window._auto_plan)
            window.btn_auto_tune.click()
            self.assertGreater(np.interp(110, f, window.current_eq["corr"]), -1.5)
            self.assertFalse(any(90 <= filt.frequency <= 130 for filt in window.current_eq["room_filters"]))

    def test_stereo_auto_lock_manual_and_verification_use_same_channel_routing(self):
        from room_eq import dsp, tuning

        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            f = np.geomspace(20, 20000, 2000)
            right = dsp.target_curve_db(f, -0.8, 1)
            left = right + 12 * np.exp(-0.5 * (np.log2(f / 110) / 0.135) ** 2)
            point = {"f": f, "raw_db": dsp.mean_power_db([left, right]), "channel_db": [left, right],
                     "capture_reference_db": 20.0, "clip": 0.2, "channels": 2,
                     "f0": 20, "f1": 20000, "fs": 48000}
            window.measurement = point
            window.measure_points = [point] * 3
            window.spin_tilt.setValue(-0.8)
            window.spin_bass.setValue(1)
            window.spin_treble_start.setValue(4700)
            window._recompute()
            original_target = window.current_eq["target"].copy()
            window.chk_lock_target.setChecked(True)
            window.btn_auto_tune.click()
            np.testing.assert_allclose(window.current_eq["target"], original_target)
            self.assertIn("4.7 kHz 起降", window.lbl_auto_plan.text())
            self.assertTrue(window.current_eq["room_filters"])
            self.assertTrue(any(filt.channel == "L" and filt.gain < -3 for filt in window.current_eq["room_filters"]))
            eq_at_peak = [np.interp(110, f, curve) for curve in window.current_eq["channel_corr"]]
            self.assertLess(eq_at_peak[0], -5)
            self.assertGreater(eq_at_peak[1] - eq_at_peak[0], 5)
            self.assertIn("80–150 Hz", window.lbl_bass_outcome.text())
            self.assertIn("听音区域预估", window.lbl_tuning_diagnostics.text())
            self.assertIn("左侧测点 左声道", window.lbl_tuning_diagnostics.text())
            self.assertIn("右侧测点 右声道", window.lbl_tuning_diagnostics.text())
            self.assertIn("左声道", window.lbl_tuning_diagnostics.text())
            self.assertIn("右声道", window.lbl_tuning_diagnostics.text())
            manual = tuning.PeakFilter(2200, -2, 1, "R")
            window._manual_filters.append(manual)
            window._recompute()
            eq = window.current_eq
            self.assertNotIn(manual, eq["room_filters"])
            self.assertIn(manual, tuning.parse_filters(eq["text"]))
            synthetic_after = [original + eq["channel_corr"][index] + eq["preamp"]
                               for index, original in enumerate((left, right))]
            window.verify_curve = dict(point, raw_db=dsp.mean_power_db(synthetic_after), channel_db=synthetic_after)
            with patch.object(QMessageBox, "information") as message:
                window._report_verification(eq)
            summary = message.call_args.args[2]
            self.assertIn("左声道 · 实测变化与当前 EQ 的预期相符", summary)
            self.assertIn("右声道 · 实测变化与当前 EQ 的预期相符", summary)
            self.assertIn("调整频段与目标的偏差", summary)
            self.assertEqual(summary.count("Hz · 原始 "), 2)
            self.assertEqual(summary.count("高频 · 与目标偏差"), 2)

    def test_prediction_and_verification_keep_the_original_midrange_reference(self):
        from room_eq import dsp

        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            f = np.geomspace(20, 20000, 2400)
            base = {"f": f, "raw_db": np.zeros_like(f), "capture_reference_db": 24.0,
                    "clip": 0.2, "f0": 20, "f1": 20000, "fs": 48000}
            window.measurement = base
            window.measure_points = [base]
            window._manual_filters.append(tuning.PeakFilter(1000, 5.0, 0.45))
            window._recompute()
            eq = window.current_eq
            fraction = 6
            reference = window._response_reference(fraction)
            predicted = window._expected_response(base, eq, fraction, reference)
            self.assertGreater(np.interp(1000, f, predicted), 4.8)
            self.assertLess(abs(np.interp(10000, f, predicted)), 0.3)
            true_after = 24.0 + eq["preamp"] + eq["corr"]
            normalized = dsp.normalize_db(f, true_after)
            window.verify_curve = dict(base, raw_db=normalized, capture_reference_db=true_after[0] - normalized[0],
                                       applied_preamp_db=eq["preamp"])
            np.testing.assert_allclose(window._verified_response(fraction, reference), predicted, atol=1e-10)
            with patch.object(QMessageBox, "information") as message:
                window._report_verification(eq)
                self.assertIn("预期相符", message.call_args.args[2])
                self.assertIn("预估", message.call_args.args[2])
                window.verify_curve = dict(base)
                window._report_verification(eq)
                self.assertIn("明显小于预期", message.call_args.args[2])

    def test_quiet_recording_can_pass_if_multiple_bands_have_high_snr(self):
        info = {"clip": 10 ** (-34.6 / 20), "f0": 20, "f1": 20000}
        frequencies = np.array([80, 100, 125])
        self.assertEqual(MainWindow._recording_issue({**info, "snr": (frequencies, np.full(3, 40))}), "")
        self.assertIn("可用扫频频段太少", MainWindow._recording_issue({**info, "snr": (frequencies, np.ones(3))}))
        loud = {**info, "clip": 1}
        self.assertIn("录音削波", MainWindow._recording_issue({**loud, "snr": (frequencies, np.full(3, 40))}))

    def test_time_domain_displays_demo_decay_and_impulse_from_the_measurement(self):
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            panel = window.time_domain
            window._show_analysis(panel)
            self.assertIs(window.tabs.currentWidget(), window.analysis_tabs)
            self.assertIs(window.analysis_tabs.currentWidget(), panel)
            self.assertIs(panel.charts.currentWidget(), panel.empty)
            self.assertFalse(panel.view.isEnabled())
            window._run_demo()
            self.assertEqual(panel.point.currentText(), "演示测点")
            self.assertIs(panel.charts.currentWidget(), panel.decay_plot)
            self.assertTrue(panel.view.isEnabled())
            self.assertFalse(panel.channel.isEnabled())
            initial = panel.decay_image.image.copy()
            self.assertEqual(initial.shape, (33, 144))
            self.assertFalse(panel.stage.model().item(2).isEnabled())
            window.spin_tone_low.setValue(3)
            window._recompute()
            panel.stage.setCurrentIndex(1)
            self.assertGreater(np.nanmax(abs(panel.decay_image.image - initial)), 1)
            panel.view.setCurrentIndex(1)
            self.assertIs(panel.charts.currentWidget(), panel.impulse_plot)
            time, samples = panel.impulse_curves[0].getData()
            self.assertAlmostEqual(time[np.argmax(abs(samples))], 0)
            self.assertFalse(panel.window_ms.isEnabled())
            baseline = dict(window.measurement, demo=False)
            retest = dict(baseline, impulses=[samples * 0.5 for samples in baseline["impulses"]],
                          applied_preamp_db=-20 * np.log10(2))
            window.measurement = baseline
            window.measure_points = [baseline, dict(baseline)]
            window.verify_curve = retest
            window.spin_tone_low.setValue(0)
            window._recompute()
            panel.view.setCurrentIndex(0)
            panel.stage.setCurrentIndex(0)
            before = panel.decay_image.image.copy()
            panel.stage.setCurrentIndex(2)
            np.testing.assert_allclose(panel.decay_image.image, before, atol=1e-8)
            panel.point.setCurrentIndex(1)
            self.assertEqual(panel.stage.currentIndex(), 0)
            self.assertFalse(panel.stage.model().item(2).isEnabled())

    def test_frequency_views_expand_and_keep_linked_horizontal_independent_vertical_ranges(self):
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            window.show()
            window._show_analysis(window.response_scroll)
            window.resize(1280, 820)
            self.app.processEvents()
            sizes = [(plot.width(), plot.height()) for plot in (window.plot_resp, window.plot_corr)]
            window.resize(1780, 1220)
            self.app.processEvents()
            for (old_w, old_h), plot in zip(sizes, (window.plot_resp, window.plot_corr)):
                self.assertGreater(plot.width(), old_w + 350)
                self.assertGreater(plot.height(), old_h + 100)
            response_y = window.plot_resp.viewRange()[1]
            window.plot_corr.set_axis_ranges(65, 360, -8, 3)
            np.testing.assert_allclose(window.plot_resp.viewRange(), [[np.log10(65), np.log10(360)], response_y])
            window.plot_resp.set_axis_ranges(50, 500, -20, 10)
            np.testing.assert_allclose(window.plot_corr.viewRange(), [[np.log10(50), np.log10(500)], [-8, 3]])
            start_height = window.plot_resp.height()
            window.response_splitter.moveSplitter(window.response_splitter.sizes()[0] - 48, 1)
            self.app.processEvents()
            self.assertLess(window.plot_resp.height(), start_height)

    def test_bass_audition_does_not_require_room_measurement(self):
        devices = [{"name": "Test speaker", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 0}]
        with patch.object(audio, "list_devices", return_value=(devices, [{"name": "Windows WASAPI"}])), \
             patch.object(audio, "default_pair", return_value=(0, None)), \
             patch.object(apo, "read_state", return_value={"installed": False}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            window._load_test_signal()
            window.spin_tone_low.setValue(2.5)
            window._update_timer.stop()
            window._recompute()
            eq = window.current_eq
            self.assertIsNone(window.measurement)
            self.assertTrue(window.btn_play_b.isEnabled())
            self.assertGreater(np.interp(140, eq["f"], eq["corr"]), 1.4)
            self.assertAlmostEqual(np.interp(45, eq["f"], eq["corr"]), 0)

    def test_system_spatial_drag_updates_saved_eq_and_bypass_restores_it(self):
        devices = [{"name": "Test speaker", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 0}]
        base = "\n".join(("Channel: all", tuning.balance_apo_line((-2, 0), (-1, 1)),
                          "GraphicEQ: 20 -2; 20000 0", tuning.PeakFilter(120, -5, 2).apo_line(),
                          *tuning.delay_apo_lines((0.25, 0))))
        with tempfile.TemporaryDirectory() as directory, \
             patch.object(audio, "list_devices", return_value=(devices, [{"name": "Windows WASAPI"}])), \
             patch.object(audio, "default_pair", return_value=(0, None)), \
             patch.object(apo, "match_endpoint", return_value={"eapo": True}), \
             patch.object(apo, "attached_devices", return_value=[("Test speaker", "test-guid")]), \
             patch.object(apo, "apply_correction", wraps=apo.apply_correction) as apply:
            root = Path(directory) / "config.txt"
            root.write_text(apo.integration_block(), encoding="utf-8")
            live = Path(apo.live_config_path(str(root)))
            live.parent.mkdir()
            live.write_text(apo.build_block(base, -2, False), encoding="utf-8")
            with patch.object(apo, "find_apo_config", return_value=str(root)):
                window = MainWindow(settings=MemorySettings())
                try:
                    def wait_for_write(count):
                        deadline = time.monotonic() + 2
                        while (apply.call_count < count or window._eq_busy) and time.monotonic() < deadline:
                            QTest.qWait(10)
                        self.assertFalse(window._eq_busy)
                        self.assertEqual(apply.call_count, count)
                        return apo.read_state()["eq"]

                    window.btn_spatial_system.click()
                    self.assertEqual(wait_for_write(1), {"text": base, "preamp": -2})
                    self.assertTrue(window.chk_spatial_experiment.isChecked())
                    self.assertIn("实时跟随", window.lbl_spatial_hint.text())
                    window._manual_filters.append(tuning.PeakFilter(400, 3, 1))
                    with patch.object(window, "_stop_play") as stop:
                        for x in (30, 45, 70):
                            window.stereo_pad.set_position(x, 50)
                        eq = wait_for_write(2)
                        stop.assert_not_called()
                    self.assertEqual(tuning.split_spatial_position(eq["text"], eq["preamp"]), (base, -2, (70, 50)))
                    self.assertEqual(tuning.parse_balance_db(eq["text"]), (-10.4, 0))
                    self.assertEqual(tuning.parse_polarity(eq["text"]), (-1, 1))
                    self.assertEqual(tuning.parse_delay_ms(eq["text"]), (0.25, 0))
                    self.assertEqual(tuning.parse_filters(eq["text"]),
                                     [tuning.PeakFilter(120, -5, 2), *tuning.elevation_filters(50)])
                    self.assertTrue(apo.read_state()["enabled"])

                    reopened = MainWindow(settings=MemorySettings())
                    try:
                        self.assertTrue(reopened.chk_spatial_experiment.isChecked())
                        self.assertEqual(reopened.stereo_pad.position(), (70, 50))
                        self.assertFalse(reopened._system_spatial_timer.isActive())
                    finally:
                        reopened.close()
                    window.stereo_pad.set_position(-50, 0)
                    eq = wait_for_write(3)
                    self.assertEqual(tuning.parse_balance_db(eq["text"]), (-2, -6))
                    self.assertEqual(tuning.parse_filters(eq["text"]), [tuning.PeakFilter(120, -5, 2)])

                    window.chk_spatial_experiment.setChecked(False)
                    self.assertEqual(wait_for_write(4), {"text": base, "preamp": -2})
                    self.assertEqual(window.stereo_pad.position(), (-50, 0))
                    window._bypass_audition_system_eq()
                    wait_for_write(5)
                    window.chk_spatial_experiment.setChecked(True)
                    window.stereo_pad.set_position(-100, 0)
                    QTest.qWait(170)
                    self.assertEqual(apply.call_count, 5)
                    self.assertFalse(apo.read_state()["enabled"])
                finally:
                    window.close()

    def test_dragging_stereo_position_updates_preview_without_stopping_playback(self):
        devices = [{"name": "Test speaker", "hostapi": 0, "max_output_channels": 2, "max_input_channels": 0}]
        with patch.object(audio, "list_devices", return_value=(devices, [{"name": "Windows WASAPI"}])), \
             patch.object(audio, "default_pair", return_value=(0, None)), \
             patch.object(apo, "read_state", return_value={"installed": False}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            window._load_test_signal()
            window.resize(920, 560)
            window.show()
            window.workflow_steps["audition"].click()
            self.app.processEvents()
            pad = window.stereo_pad
            self.assertFalse(pad.isVisible())
            window.workflow_steps["spatial"].click()
            self.assertIs(window.tabs.currentWidget(), window.workbench_scroll)
            self.assertTrue(window.workflow_steps["spatial"].isChecked())
            self.assertTrue(pad.isVisible())
            self.assertFalse(pad.isEnabled())
            self.assertFalse(window.chk_spatial_experiment.isChecked())
            window.chk_spatial_experiment.setChecked(True)
            self.assertTrue(pad.isEnabled())
            self.assertEqual(pad.position(), (0, 0))
            self.assertEqual(pad.width(), pad.height())
            self.assertTrue(window.btn_play_b.isEnabled())
            self.assertTrue(window.btn_spatial_play.isEnabled())
            center = pad.rect().center() + QPoint(1, 1)
            upper_right = QPoint(pad.width() - 23, 23)
            QTest.mousePress(pad, Qt.LeftButton, pos=center)
            QTest.mouseMove(pad, pos=upper_right)
            self.assertEqual(pad.position(), (100, 100))
            QTest.mouseRelease(pad, Qt.LeftButton, pos=upper_right)
            with patch.object(window, "_stop_play") as stop:
                window._recompute_pending()
                stop.assert_not_called()
            eq = window.current_eq
            self.assertIn("Copy: L=0.25118864*L R=1.00000000*R", eq["text"])
            self.assertEqual(tuning.parse_filters(eq["text"]), list(tuning.elevation_filters(100)))
            self.assertFalse(eq["audition_filters"])
            self.assertTrue(window.btn_play_b.isEnabled())
            self.assertFalse(window.btn_play_room.isEnabled())
            np.testing.assert_allclose(eq["channel_corr"][0] - eq["channel_corr"][1], -12)
            self.assertLess(abs(np.interp(80, eq["f"], eq["channel_corr"][1])), 0.01)
            with patch.object(window, "play_worker") as player:
                window.btn_play_b.setChecked(True)
                window.chk_spatial_experiment.setChecked(False)
                window._recompute_pending()
                player.set_position_effect.assert_called_once_with((1.0, 1.0), 0)
                self.assertFalse(pad.isEnabled())
                self.assertEqual(pad.position(), (100, 100))
                self.assertFalse(window.current_eq["filters"])
                self.assertNotIn("Copy:", window.current_eq["text"])
                window.chk_spatial_experiment.setChecked(True)
                window._recompute_pending()
                self.assertEqual(window.current_eq["text"], eq["text"])
            window._run_demo()
            self.assertTrue(window._auto_tune())
            self.assertEqual(pad.position(), (100, 100))
            window.btn_center_stereo.click()
            window._recompute_pending()
            self.assertEqual(pad.position(), (0, 0))
            self.assertNotIn("Copy:", window.current_eq["text"])
            self.assertNotIn("Filter: ON PK Fc 7100.0 Hz", window.current_eq["text"])

    def test_mono_output_can_play_original_with_a_channel_specific_preview(self):
        devices = [{"name": "Mono speaker", "hostapi": 0, "max_output_channels": 1, "max_input_channels": 0}]
        with patch.object(audio, "list_devices", return_value=(devices, [{"name": "Windows WASAPI"}])), \
             patch.object(audio, "default_pair", return_value=(0, None)), \
             patch.object(apo, "read_state", return_value={"installed": False}):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            window._load_test_signal()
            samples = window.audition_source["data"]
            window.audition_source["data"] = np.column_stack((samples, samples / 2))
            window._manual_filters.append(tuning.PeakFilter(110, -2, 2, "L"))
            window._recompute()
            self.assertTrue(window.btn_play_a.isEnabled())
            self.assertFalse(window.btn_play_b.isEnabled())
            with patch.object(audio, "resolve_device", return_value=0), \
                 patch.object(window, "_output_samplerate", return_value=48000), \
                 patch("room_eq.main_window.PrepareWorker") as worker:
                window.btn_play_a.click()
                np.testing.assert_allclose(worker.call_args.args[0], 0.75 * samples)
                self.assertEqual(worker.call_args.kwargs["filters"], ())
                window.prepare_worker = None

    def test_stopped_background_preparation_does_not_autoplay(self):
        with patch.object(audio, "list_devices", return_value=([], [])), \
             patch.object(audio, "default_pair", return_value=(None, None)), \
             patch.object(apo, "read_state", return_value={"installed": False}), \
             patch.object(apo, "helper_ready", return_value=False):
            window = MainWindow(settings=MemorySettings())
            self.addCleanup(window.close)
            token = window._prepare_token
            worker = PrepareWorker(np.ones((256, 2)) * 0.1, 48000, 48000, parent=window)
            window.prepare_worker = worker
            worker.ready.connect(lambda data: window._on_prepared("test", data, 48000, 0, False, token, 0))
            worker.finished.connect(window._on_prepare_finished)
            with patch.object(window, "_start_playback") as start:
                worker.start()
                window._stop_play()
                deadline = time.monotonic() + 5
                while window.prepare_worker is not None and time.monotonic() < deadline:
                    self.app.processEvents()
                    time.sleep(0.01)
                self.assertIsNone(window.prepare_worker)
                start.assert_not_called()
