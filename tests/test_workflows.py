"""关键界面流程回归测试，不打开音频设备或修改系统配置。"""
import os
import unittest
import tempfile
from types import SimpleNamespace
from unittest.mock import Mock, patch

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")
from room_eq import apo
from room_eq.main_window import MainWindow


class TestWorkflows(unittest.TestCase):
    def test_cancelled_preparation_cannot_restart_playback(self):
        window = SimpleNamespace(_prepare_token=2, _start_playback=Mock(), _play_cache={})
        MainWindow._on_prepared(window, "stale", {}, 48000, 0, False, 1, 0)
        window._start_playback.assert_not_called()
        self.assertEqual(window._play_cache, {})

    def test_bad_measurement_does_not_auto_apply(self):
        for peak in (0.001, 1.0):
            window = SimpleNamespace(
                _set_measuring=Mock(), plot_resp=Mock(), _recompute=Mock(),
                lbl_meas_status=Mock(), chk_auto_apply=Mock(), current_eq={"text": "EQ"},
                lbl_work_activity=Mock(), _recording_issue=MainWindow._recording_issue,
                _invalidate_level_check=Mock(),
                _disabled_room_filters=set(),
                _apo_state={"installed": True, "attached": 1}, _run_apply=Mock(),
                _restore_previous_eq=Mock(), statusBar=Mock(return_value=Mock()),
            )
            window.chk_auto_apply.isChecked.return_value = True
            MainWindow._on_measure_finished(window, {"clip": peak})
            window._run_apply.assert_not_called()
            window._invalidate_level_check.assert_called_once()
            window._restore_previous_eq.assert_called_once()

    def test_apply_uses_background_path(self):
        window = SimpleNamespace(
            _run_apply=Mock(), _eq_busy=False, _measuring=False, _restore_eq=None,
            _update_timer=Mock(), _update_apo_status=Mock(), _system_apply_issue=Mock(return_value=""),
            _apo_state={"attached": 1},
        )
        window._update_timer.isActive.return_value = False
        MainWindow._apply_eq(window)
        window._run_apply.assert_called_once_with(enabled=True)

    def test_toggle_saved_eq_without_new_measurement(self):
        eq = {"text": "GraphicEQ: 20 -2; 20000 0", "preamp": 0.0}
        window = SimpleNamespace(
            current_eq=None, _apo_state={"enabled": True, "eq": eq},
            _run_apply=Mock(), statusBar=Mock(return_value=Mock()), lbl_meas_status=Mock(),
        )
        MainWindow._toggle_eq(window)
        window._run_apply.assert_called_once_with(enabled=False, auto=True, eq=eq)

    def test_audition_blocks_double_eq(self):
        window = SimpleNamespace(
            audition_source={"data": [0.0]}, _apo_state={"enabled": True}, _measuring=False,
            _update_apo_status=Mock(),
        )
        with patch("room_eq.main_window.QMessageBox.information") as message:
            MainWindow._play(window, True)
        message.assert_called_once()

    def test_failed_measurement_restores_previous_eq(self):
        window = SimpleNamespace(
            _restore_previous_eq=Mock(), _set_measuring=Mock(), lbl_work_activity=Mock(),
            _show_level_check_status=Mock(),
            lbl_meas_status=Mock(), statusBar=Mock(return_value=Mock()),
        )
        MainWindow._on_measure_failed(window, "测量已取消")
        window._restore_previous_eq.assert_called_once()

    def test_auto_apply_waits_for_third_valid_point_and_keeps_restore_snapshot(self):
        point = {"clip": 0.2, "channels": 2, "fs": 48000, "extra_point": True, "point_index": 1}
        window = SimpleNamespace(
            _set_measuring=Mock(), plot_resp=Mock(), _recompute=Mock(), lbl_meas_status=Mock(),
            chk_auto_apply=Mock(), chk_guide=Mock(isChecked=Mock(return_value=False)),
            _recording_issue=MainWindow._recording_issue,
            _auto_tune=Mock(return_value=True),
            _mark_latest_response=Mock(),
            _system_apply_issue=Mock(return_value=""), _update_apo_status=Mock(),
            measurement=point, measure_points=[point], _apo_state={"attached": 1},
            current_eq={"filters": [], "gains": [0, -1]},
            _run_apply=Mock(return_value=True), _restore_previous_eq=Mock(), statusBar=Mock(return_value=Mock()),
            _restore_eq={"text": "previous"},
        )
        window.chk_auto_apply.isChecked.return_value = True
        MainWindow._on_measure_finished(window, point)
        window._auto_tune.assert_not_called()
        window._run_apply.assert_not_called()
        MainWindow._on_measure_finished(window, dict(point, point_index=2))
        window._auto_tune.assert_called_once()
        window._run_apply.assert_called_once_with(enabled=True, auto=True, restore_on_failure=True)
        self.assertEqual(window._restore_eq, {"text": "previous"})

    def test_failed_auto_apply_restores_previous(self):
        window = SimpleNamespace(
            _eq_busy=True, _restore_eq={"text": "previous"},
            _update_apo_status=Mock(), _restore_previous_eq=Mock(),
        )
        with patch("room_eq.main_window.QMessageBox.warning"):
            MainWindow._on_apply_done(window, {"ok": False}, True, restore_on_failure=True)
        window._restore_previous_eq.assert_called_once()

    def test_old_helper_requires_upgrade(self):
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "config.txt")
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(apo.build_block("GraphicEQ: 20 0; 20000 0", 0, True))
            self.assertFalse(apo.helper_ready(path))


if __name__ == "__main__":
    unittest.main()
