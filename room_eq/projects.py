"""Portable editable sessions. Decode data only, never execute stored APO text."""
import base64
from contextlib import ExitStack
from dataclasses import asdict
import gzip
import json
from pathlib import Path

import numpy as np
from PySide6.QtCore import QIODevice, QSaveFile, QSignalBlocker
from PySide6.QtWidgets import QFileDialog, QMessageBox, QComboBox, QMenu

from . import __version__, tuning

LIMIT = 96 * 1024 * 1024
FORMAT = "AutoEQ.project.1"
FIELDS = ("fs", "f", "raw_db", "capture_reference_db", "channel_db", "impulses", "channel_peaks",
          "snr", "clip", "channels", "arrival_difference_ms", "point_index", "setup", "demo",
          "duration", "f0", "f1", "applied_preamp_db", "applied_eq_text", "summary")


def encode(value):
    if isinstance(value, np.ndarray):
        return {"array": base64.b64encode(value.astype("<f8", copy=False).tobytes()).decode(),
                "shape": value.shape}
    if isinstance(value, np.generic):
        return value.item()
    raise TypeError("无法保存此数据类型")


def require(ok):
    if not ok:
        raise ValueError("工程数据不完整、超出支持范围或版本不兼容。")


def decode(obj):
    if "array" not in obj:
        return obj
    shape = obj["shape"]
    require(1 <= len(shape) <= 2 and all(type(i) is int and 1 <= i <= 2_000_000 for i in shape))
    values = np.frombuffer(base64.b64decode(obj["array"], validate=True), dtype="<f8").reshape(shape)
    require(np.isfinite(values).all())
    return values


def capture(w):
    def point(p):
        return {k: p[k] for k in FIELDS if k in p} if p else None

    return dict(format=FORMAT, version=__version__, points=[point(p) for p in w.measure_points or [w.measurement]],
                repeat=point(w._repeat_measurement), verify=point(w.verify_curve), target_nodes=w._target_nodes,
                calibration=w.mic_calibration, plan=asdict(w._auto_plan) if w._auto_plan else None,
                controls=[c.currentData() if isinstance(c, QComboBox) else c.value() for c in w._tuning_controls()],
                manual=list(map(asdict, w._manual_filters)), muted=list(map(asdict, w._disabled_manual_filters)),
                disabled=list(map(asdict, w._disabled_room_filters)), locked=w._locked_room_gain,
                preset=w.cb_bass_target.currentIndex(), position=w.stereo_pad.position(),
                spatial=w.chk_spatial_experiment.isChecked(), alignment=w._channel_alignment(),
                automatic=w.chk_auto_alignment.isChecked(), selected=w._selected_response_key,
                order=w._response_order, reference=w.ref_data)


def save(w, path):
    w._recompute()
    raw = json.dumps(capture(w), default=encode, allow_nan=False, ensure_ascii=False).encode()
    require(len(raw) <= LIMIT)
    data = gzip.compress(raw, compresslevel=2)
    file = QSaveFile(str(path))
    if not file.open(QIODevice.WriteOnly) or file.write(data) != len(data) or not file.commit():
        raise OSError(file.errorString())


def axis(f, values):
    require(isinstance(f, np.ndarray) and isinstance(values, np.ndarray)
            and f.ndim == 1 and f.shape == values.shape and 2 <= len(f) <= 524289
            and (np.diff(f) > 0).all() and 0 <= f[0] < f[-1] <= 400000 and np.max(abs(values)) <= 1000)


def number(x, low, high):
    require(type(x) in (float, int) and low <= x <= high)


def validate_point(p):
    f = p["f"]
    axis(f, p["raw_db"])
    require(len(f) >= 16)
    number(p["fs"], 8000, 384000)
    number(p["clip"], 0, 2)
    if p.get("demo"):
        p.setdefault("channels", 1)
        p.setdefault("f0", 20)
        p.setdefault("f1", 20000)
    else:
        devices, start, end, duration, level, stereo = p["setup"]
        require(len(devices) == 2 and all(d is None or (len(d) == 3 and isinstance(d[0], str)) for d in devices))
        number(start, 10, 200)
        number(end, 1000, 20000)
        number(duration, 3, 30)
        number(level, 5, 100)
        require(type(stereo) is bool)
        p["setup"] = (tuple(tuple(d) if d else None for d in devices), start, end, duration, level, stereo)
    number(p["f0"], 10, 200)
    number(p["f1"], 1000, 20000)
    require(p["channels"] in (1, 2))
    for key in ("arrival_difference_ms", "capture_reference_db", "applied_preamp_db"):
        if p.get(key) is not None:
            number(p[key], -1000, 1000)
    if p.get("channel_db") is not None:
        ch = p["channel_db"]
        require(ch.shape == (p["channels"], len(f)) and np.max(abs(ch)) <= 1000)
    else:
        require(p["channels"] == 1)
    if p.get("snr") is not None:
        axis(*p["snr"])
    if p.get("impulses"):
        require(len(p["impulses"]) == p["channels"])
        for impulse in p["impulses"]:
            require(impulse.ndim == 1 and np.max(abs(impulse)) <= 1e10)
    for peak in p.get("channel_peaks") or ():
        number(peak, 0, 2)


def filters(rows, manual=False):
    require(len(rows) <= (12 if manual else 256))
    result = []
    for row in rows:
        p = tuning.PeakFilter(**row)
        number(p.frequency, 10, 20000)
        number(p.q, .01, 100)
        number(p.gain, -12, 12)
        require(p.channel in ("L", "R", "all"))
        result.append(p)
    return result


def load(path):
    require(Path(path).stat().st_size <= LIMIT)
    with gzip.open(path, "rb") as stream:
        raw = stream.read(LIMIT + 1)
    require(len(raw) <= LIMIT)
    data = json.loads(raw.decode(), object_hook=decode)
    require(data["format"] == FORMAT and 1 <= len(data["points"]) <= 5)
    require(all(isinstance(p, dict) for p in data["points"]))
    require(type(data["spatial"]) is bool and type(data["automatic"]) is bool)
    require(type(data["preset"]) is int)
    nodes = data.get("target_nodes", [])
    require(len(nodes) <= 32)
    last = 0
    for hz, gain in nodes:
        number(hz, 20, 20000)
        number(gain, -6, 6)
        require(hz > last)
        last = hz
    main = data["points"][0]
    for p in [*data["points"], data["repeat"], data["verify"]]:
        if p is not None:
            validate_point(p)
            require(all(p.get(k) == main.get(k) for k in ("setup", "channels", "fs")))
            require(bool(p.get("demo")) == bool(main.get("demo")))
    if main.get("demo"):
        require(len(data["points"]) == 1 and not data["repeat"] and not data["verify"])
    if data["verify"]:
        v = data["verify"]
        require(isinstance(v["applied_eq_text"], str) and isinstance(v.get("summary", ""), str))
        number(v["applied_preamp_db"], -1000, 1000)
        v["historical"] = True
        v.pop("evidence", None)
    for name in ("calibration", "reference"):
        if obj := data[name]:
            axis(obj["f"], obj["db"])
            if name == "reference":
                require(isinstance(obj["name"], str) and "<" not in obj["name"])
            else:
                require(obj["f"][0] > 0 and np.max(abs(obj["db"])) <= 100)
    if data["plan"]:
        plan = tuning.AutoTunePlan(**data["plan"])
        for key, value in asdict(plan).items():
            if key != "single_position":
                number(value, -100, 20000)
        require(type(plan.single_position) is bool and plan.smooth_fraction in (3, 6, 12)
                and plan.graphic_points in (31, 61, 121))
        number(plan.max_boost, 0, tuning.MAIN_SEAT_ROOM_BOOST_DB if plan.single_position
               else tuning.REGION_ROOM_BOOST_DB)
        number(plan.low_hz, 20, 200)
        number(plan.high_hz, 100, 500)
        number(plan.tone_high_hz, 20, 20000)
    for k in ("manual", "muted", "disabled"):
        filters(data[k], k != "disabled")
    if data["locked"] is not None:
        number(data["locked"], -60, 60)
    require(len(data["position"]) == 2 and len(data["alignment"]) == 3)
    for x in data["position"]:
        number(x, -100, 100)
    for row, bounds in zip(data["alignment"], ((0, 60), (-12, 0), (-1, 1)), strict=True):
        require(len(row) == 2)
        for x in row:
            number(x, *bounds)
    require(all(x in (-1, 1) for x in data["alignment"][2]))
    require(all(k in (None, 0, 1, 2, 3, 4, "verify", "demo", "repeat")
                for k in [data["selected"], *data["order"]]))
    return data


def restore(w, data):
    require(not w._measuring and not w._eq_busy and w._restore_eq is None)
    controls = w._tuning_controls()
    plan = tuning.AutoTunePlan(**data["plan"]) if data["plan"] else None
    values = data["controls"]
    for c, value in zip(controls, values, strict=True):
        number(value, -20000, 20000)
        if isinstance(c, QComboBox):
            require(c.findData(value) >= 0)
        elif c is w.spin_maxboost:
            number(value, 0, plan.max_boost if plan else tuning.room_boost_limit(data["calibration"] is not None))
        elif c is w.spin_high_limit:
            number(value, max(100, values[4] * 2), 500)
        else:
            number(value, c.minimum(), c.maximum())
    number(data["preset"], 0, w.cb_bass_target.count() - 1)
    previous = capture(w)
    previous["verify"] = w.verify_curve
    previous["repeat"] = w._repeat_measurement
    previous["points"] = w.measure_points or [w.measurement]
    w._stop_play()
    w._stop_rta()
    w._system_spatial_timer.stop()
    try:
        install(w, data)
    except Exception:
        install(w, previous)
        raise
    w._open_workbench_stage("plan")
    mismatch = w.measurement.get("setup") and w.measurement["setup"] != w._measurement_setup()
    message = ("设备与工程不匹配。请换回原设备后再应用或复测。" if mismatch
               else "工程已恢复到预览。系统 EQ 未改变，重新扫频前会检查电平。")
    w.lbl_meas_status.setText(message)
    w.statusBar().showMessage(message, 12000)


def install(w, data):
    main = data["points"][0]
    w.measurement = main
    w.measure_points = data["points"] if main and not main.get("demo") else []
    w._repeat_measurement = data["repeat"]
    w.verify_curve = data["verify"]
    w._response_order = list(data["order"])
    w._selected_response_key = data["selected"]
    w.mic_calibration = data["calibration"]
    w.lbl_mic_cal.setText("使用工程中的麦克风校准，请核对设备和朝向。" if w.mic_calibration
                          else "可导入与当前麦克风和朝向匹配的校准文件。")
    w._auto_plan = plan = tuning.AutoTunePlan(**data["plan"]) if data["plan"] else None
    w._auto_source = (main, len(w.measure_points), w.mic_calibration, w._repeat_measurement) if plan else None
    w._room_fit_cache = w._spectral_fit_cache = w._reviewed_preview = None
    w._locked_room_gain = data["locked"]
    w._target_nodes = tuple(tuple(node) for node in data.get("target_nodes", ()))
    w._manual_filters = filters(data["manual"], True)
    w._disabled_manual_filters = set(filters(data["muted"], True))
    w._disabled_room_filters = set(filters(data["disabled"]))
    w._level_check_passed = False
    w._last_level_setup = None
    w._show_level_check_status("")
    w._clear_ref()
    w.ref_data = data["reference"]
    if w.ref_data:
        w.lbl_ref.setText("参考 · " + w.ref_data["name"])
    setup = (main or {}).get("setup")
    w._alignment_output = setup[0][0] if setup else w._measurement_setup()[0][0]
    sweep = (w.spin_f0, w.spin_f1, w.spin_duration, w.slider_level, w.chk_stereo_measure)
    controls = w._tuning_controls()
    with ExitStack() as stack:
        for c in (*controls, *sweep, w.cb_bass_target, w.chk_lock_target, w.chk_auto_alignment,
                  w.stereo_pad, w.chk_spatial_experiment, *(c for row in w.alignment_controls for c in row)):
            stack.enter_context(QSignalBlocker(c))
        if setup:
            for c, val in zip(sweep[:4], setup[1:5], strict=True):
                c.setValue(val)
            w.chk_stereo_measure.setChecked(setup[5])
        w.cb_bass_target.setCurrentIndex(data["preset"])
        w.chk_lock_target.setChecked(data["locked"] is not None)
        w.spin_high_limit.setMinimum(max(100, 2 * data["controls"][4]))
        w.spin_maxboost.setMaximum(plan.max_boost if plan and w.measure_points
                                   else tuning.room_boost_limit(w.mic_calibration is not None))
        for c, val in zip(controls, data["controls"], strict=True):
            if isinstance(c, QComboBox):
                c.setCurrentIndex(c.findData(val))
            else:
                c.setValue(val)
        for i, (delay, trim, flip) in enumerate(w.alignment_controls):
            delay.setValue(data["alignment"][0][i])
            trim.setValue(data["alignment"][1][i])
            flip.setChecked(data["alignment"][2][i] == -1)
        w.chk_auto_alignment.setChecked(data["automatic"])
        w.stereo_pad.set_position(*data["position"])
        w.chk_spatial_experiment.setChecked(data["spatial"])
    w._stereo_position_edited = any(data["position"])
    w._show_position_label(*data["position"])
    w.lbl_level.setText(f"{w.slider_level.value()}%")
    w.lbl_strength.setText(f"{w.slider_strength.value()}%")
    w.plot_resp.set_verify(None, None)
    w._recompute()


def recent(w):
    try:
        items = json.loads(w._settings.value("projects/recent", "[]"))
        return [p for p in items if isinstance(p, str) and Path(p).suffix.lower() == ".aeq"][:8] if isinstance(items, list) else []
    except (TypeError, ValueError):
        return []


def remember(w, path):
    path = str(Path(path).absolute())
    items = [path, *(old for old in recent(w) if Path(old) != Path(path))]
    w._settings.setValue("projects/recent", json.dumps(items[:8]))


def choose(w):
    paths = recent(w)
    if not paths:
        open_dialog(w)
        return
    menu = QMenu(w)
    browse = menu.addAction("浏览工程文件…")
    menu.addSeparator()
    entries = {menu.addAction(f"{Path(p).stem}    ·    {Path(p).parent.name}".replace("&", "&&")): p for p in paths}
    for action, path in entries.items():
        action.setToolTip(path)
    menu.setToolTipsVisible(True)
    menu.addSeparator()
    clear = menu.addAction("清空最近记录（保留文件）")
    button = w.btn_load_project
    action = menu.exec(button.mapToGlobal(button.rect().bottomLeft()))
    if action == clear:
        w._settings.setValue("projects/recent", "[]")
    elif action == browse:
        open_dialog(w)
    elif action in entries:
        open_dialog(w, entries[action])
    menu.deleteLater()


def save_dialog(w):
    path, _ = QFileDialog.getSaveFileName(w, "保存可编辑工程", "AutoEQ.aeq", "AutoEQ 工程 (*.aeq)")
    if not path:
        return False
    try:
        save(w, path)
    except Exception as exc:
        QMessageBox.warning(w, "工程保存失败", str(exc))
        return False
    remember(w, path)
    w.statusBar().showMessage(f"已保存工程 · {Path(path).name}", 6000)
    return True


def open_dialog(w, path=None):
    if not path:
        path, _ = QFileDialog.getOpenFileName(w, "打开可编辑工程", "", "AutoEQ 工程 (*.aeq)")
    if not path:
        return
    try:
        data = load(path)
        setup = data["points"][0].get("setup")
        text = "打开后将替换测量、校准、扫频电平和调音预览。不会切换设备、发声或写入系统。"
        if setup:
            text += f"\n扫频电平 {setup[4]}% · 请在下次扫频前核对音量。"
            if setup[0] != w._measurement_setup()[0]:
                text += "\n当前设备与工程不匹配，请换回原设备后再应用。"
        if w.measurement:
            choice = QMessageBox.question(w, "是否先保存当前工程？", text,
                QMessageBox.Save | QMessageBox.Discard | QMessageBox.Cancel, QMessageBox.Cancel)
            if choice == QMessageBox.Cancel or (choice == QMessageBox.Save and not save_dialog(w)):
                return
        elif QMessageBox.question(w, "打开工程", text, QMessageBox.Ok | QMessageBox.Cancel,
                                  QMessageBox.Cancel) != QMessageBox.Ok:
            return
        restore(w, data)
        remember(w, path)
    except Exception as exc:
        QMessageBox.warning(w, "工程打开失败", str(exc))
