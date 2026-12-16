"""User-initiated trials. Keep the normal capture and playback engines as the source of truth."""
from datetime import datetime
import secrets
import json
from pathlib import Path

import numpy as np
from PySide6.QtCore import QTimer, QSaveFile, QIODevice
from PySide6.QtGui import QPdfWriter, QTextDocument
from PySide6.QtWidgets import (QDialog, QFileDialog, QHBoxLayout, QLabel, QMessageBox,
                               QComboBox, QPlainTextEdit,
                               QProgressBar, QPushButton, QVBoxLayout)

from PySide6.QtWidgets import QTextBrowser
from .theme import current_colors
from . import apo, review, preferences, __version__
from .workers import MeasurementWorker


class Sweep(QDialog):
    def __init__(self, w, params):
        super().__init__(w)
        self.setWindowTitle("主听位 · 闭环复测")
        self.setMinimumWidth(360)
        self.point = None
        self.problem = ""
        self.cancelled = False
        self.worker = MeasurementWorker(params["out"], params["in"], {
            **params, "verify": True, "point_index": 0, "noise_preroll": .75, "measure_alignment": True}, self)
        layout = QVBoxLayout(self)
        layout.addWidget(QLabel("正在验证试调方案，请保持安静，勿移动麦克风。"))
        bar = QProgressBar()
        layout.addWidget(bar)
        cancel = QPushButton("取消并恢复")
        layout.addWidget(cancel)
        cancel.clicked.connect(self.reject)
        self.worker.progress.connect(bar.setValue)
        self.worker.result_ready.connect(self.received)
        self.worker.error.connect(self.failed)
        self.worker.finished.connect(self.accept)
        self.timer = QTimer(self)
        self.timer.setSingleShot(True)
        self.timer.timeout.connect(self.worker.start)

    def received(self, point):
        self.point = point

    def failed(self, message):
        self.problem = message

    def reject(self):
        self.cancelled = True
        self.timer.stop()
        if self.worker.isRunning():
            self.worker.cancel()
        else:
            super().reject()

    def capture(self):
        self.timer.start(500)
        self.exec()
        self.worker.wait()
        if self.cancelled or self.point is None:
            raise ValueError(self.problem or "复测已取消或未返回结果。")
        return self.point


def set_pair(w, controls, values):
    for control, value in zip(controls, values, strict=True):
        control.setValue(value)
    w._recompute()


def refine(w):
    w._recompute()
    params = w._capture_settings()
    if not params or not w.btn_refine.isEnabled() or not params["skip_level_check"]:
        QMessageBox.information(w, "暂不能优化", "请检查设备与电平，并完成一次当前单点方案复测。")
        return
    previous = w.verify_curve["evidence"]
    eq = w.current_eq
    old = dict(w._apo_state["eq"])
    controls = w.slider_strength, w.spin_spectral_strength
    start = tuple(int(c.value()) for c in controls)
    proposal = review.suggest(previous, (eq["room_filters"], eq["spectral_filters"]), start, w.measurement["fs"])
    original_bank = list(w._manual_filters)
    original_verify = w.verify_curve
    additions = []
    if proposal:
        detail = f"低频 {start[0]}% → {proposal[0]}%　中高频 {start[1]}% → {proposal[1]}%"
    else:
        additions = review.residual_filters(previous, w.measurement["fs"], 12 - len(original_bank),
                                             max_cut=-w.spin_maxcut.value(), max_boost=w.spin_maxboost.value())
        if not additions or any(p in original_bank for p in additions):
            QMessageBox.information(w, "保留当前方案", "暂无符合条件的试调。请检查残差和可用手动 PEQ 槽位。")
            return
        proposal = start
        detail = "按复测残差追加到手动 PEQ，可能抵消个人音色偏好。\n" + "\n".join(
            f"{p.channel}   {p.frequency:g} Hz   {p.gain:+.1f} dB   Q {p.q:g}" for p in additions)
    if QMessageBox.question(w, "试调并再次扫频",
            detail + "\n"
            "请保持主听位和音量不变。确认后会临时写入系统并扫频一次。\n"
            "平均偏差至少降低 0.15 dB 且各声道退步不超过 0.05 dB 才保留，否则尝试恢复。",
            QMessageBox.Ok | QMessageBox.Cancel, QMessageBox.Cancel) != QMessageBox.Ok:
        return
    w._stop_play()
    w._stop_rta()
    candidate = None
    keep = False
    message = ""
    dialog = None
    try:
        w._manual_filters = original_bank + additions
        set_pair(w, controls, proposal)
        new = w.current_eq
        delta = (np.asarray(new["channel_corr"]) - eq["channel_corr"]) + new["preamp"] - eq["preamp"]
        if not new["quality_ok"] or not np.isfinite(delta).all() or np.max(np.abs(delta)) > 3:
            raise ValueError("试调电平变化过大或参数不可用，已停止。")
        w._update_apo_status()
        if w._apo_state.get("attached") != 1 or w._verification_issue(w._current_output_endpoint()):
            raise ValueError("设备或挂载状态已改变。")
        dialog = Sweep(w, params)
        candidate = {k: new[k] for k in ("text", "preamp")}
        result = apo.apply_correction(**_args(candidate), expected_eq=old)
        if not result["ok"] and not result.get("write_attempted"):
            candidate = None
        if not result["ok"]:
            raise ValueError(result["message"])
        state = apo.read_state()
        if not state.get("enabled") or state.get("eq") != candidate or state.get("attached") != 1:
            raise ValueError("写入后无法确认系统配置，未开始扫频。")
        point = dialog.capture()
        problem = w._recording_issue(point)
        if problem:
            w._invalidate_level_check(problem)
            raise ValueError(problem)
        w._update_apo_status()
        if (not w._apo_state.get("enabled") or w._apo_state.get("eq") != candidate
                or w._apo_state.get("attached") != 1 or w._verification_issue(w._current_output_endpoint())):
            raise ValueError("复测时设备或系统 EQ 已改变。")
        evidence = review.evaluate(w, point)
        if not evidence or not evidence.improves(previous):
            raise ValueError("复测改善不足或证据不一致。")
        w._verify_eq = candidate
        w._finish_verify_measure(point)
        verified = (w.verify_curve or {}).get("evidence")
        keep = verified is not None and verified.improves(previous)
    except Exception as exc:
        message = str(exc)
    finally:
        if dialog:
            dialog.deleteLater()
        if not keep:
            try:
                state = apo.read_state()
                if candidate and state.get("eq") == candidate and state.get("enabled"):
                    restored = apo.apply_correction(**_args(old), expected_eq=candidate)
                    message += "\n已恢复上一方案。" if restored["ok"] else "\n恢复失败，请检查系统 EQ。" + restored["message"]
                elif state.get("eq") != old or not state.get("enabled"):
                    message += "\n系统状态已改变，未覆盖外部设置，请检查系统 EQ。"
            except Exception as exc:
                message += f"\n无法确认恢复结果，请检查系统 EQ。{exc}"
            w._manual_filters = original_bank
            w.verify_curve = original_verify
            set_pair(w, controls, start)
            w._update_apo_status()
            QMessageBox.warning(w, "未保留试调方案", message or "复测未通过。")
        else:
            w.statusBar().showMessage("实测改善，已保留试调方案。", 8000)


def _args(eq):
    return dict(graphic_line=eq["text"], preamp_db_value=eq["preamp"])


def diagnosis(w):
    w._recompute()
    verified = w.verify_curve or {}
    evidence = verified.get("evidence") if (w._verification_matches_preview()
        and verified.get("target_snapshot") == review.snapshot(w)) else None
    e = evidence or review.evaluate(w)
    if e is None:
        QMessageBox.information(w, "声学诊断", "有效频段不足，或分声道方案缺少左右实测。请检查校准范围、录音质量和声道设置。")
        return
    rows, notes = review.diagnostics(e)
    c = current_colors()
    box = QDialog(w)
    box.setWindowTitle("主听位 · 声学诊断与校正成果")
    box.resize(710, 585)
    layout = QVBoxLayout(box)
    title = QLabel(e.label if evidence else e.status)
    title.setObjectName("sectionTitle")
    layout.addWidget(title)
    browser = QTextBrowser()
    layout.addWidget(browser)
    html = [f"<p>{e.frequencies[0]:.0f}–{e.frequencies[-1]:.0f} Hz　·　可信频点 {e.valid.mean():.0%}"
            "　·　1/12 倍频程　·　单位 dB</p>",
            '<table width="100%" cellspacing="2" cellpadding="6">']
    for i, row in enumerate([["主听位指标", "原始", "预估", "复测"], *rows]):
        html.append("<tr>")
        for j, text in enumerate(row):
            color = c[("text", "smooth", "corr", "verify")[j]]
            bg = c["panel" if i % 2 else "field"]
            align = "left" if not j else "right"
            html.append(f'<td bgcolor="{bg}" align="{align}"><font color="{color}">{text}</font></td>')
        html.append("</tr>")
    html.append("</table><p>偏差与左右差异取均方根，低频超出量取峰值。数值越小表示偏差越小。"
                "按可信频点计算，已扣除前级衰减。缺少复测时用横线表示。</p>")
    if w.measurement.get("snr") is None:
        notes.append("缺少底噪测量，频点覆盖率只反映可用范围，不能说明信噪比合格。")
    if not w.mic_calibration:
        notes.append("麦克风未校准，高频偏差可能含麦克风自身响应。")
    arrival = w.measurement.get("arrival_difference_ms")
    if arrival is not None:
        delay = f"右减左到达时差 {arrival:+.2f} ms"
        if evidence and verified.get("arrival_difference_ms") is not None:
            delay += f" → {verified['arrival_difference_ms']:+.2f} ms"
        notes.append(delay)
    if notes:
        html.append("<h3>检查建议与测量条件</h3>" + "".join(f"<p>• {note}</p>" for note in notes))
    browser.setHtml("".join(html))
    if evidence:
        save = QPushButton("导出复测 PDF")
        save.clicked.connect(lambda: export_pdf(w))
        layout.addWidget(save)
    close = QPushButton("关闭")
    close.clicked.connect(box.accept)
    layout.addWidget(close)
    box.exec()
    box.deleteLater()


def export_pdf(w):
    data = w.verify_curve
    path, _ = QFileDialog.getSaveFileName(w, "导出最近一次复测", "AutoEQ.pdf", "PDF (*.pdf)")
    if not path:
        return
    output = QSaveFile(path)
    if not output.open(QIODevice.WriteOnly):
        QMessageBox.warning(w, "导出失败", output.errorString())
        return
    writer = QPdfWriter(output)
    writer.setResolution(96)
    doc = QTextDocument()
    table = ""
    if data.get("evidence"):
        rows, notes = review.diagnostics(data["evidence"])
        table = "\n\n主听位 · 原始 / 预估 / 复测（dB）\n" + "\n".join(
            row[0] + "    " + " / ".join(row[1:]) for row in rows)
        table += "\n" + "\n".join(notes)
    doc.setPlainText(f"AutoEQ    /    主听位复测报告    v{__version__}\n"
                     f"导出于 {datetime.now():%Y-%m-%d %H:%M}    采样率 {data.get('fs')} Hz\n\n"
                     + data["summary"] + table + f"\n\n前级 {data['applied_preamp_db']:+.2f} dB\n"
                     + data["applied_eq_text"])
    doc.print_(writer)
    del writer
    if not output.commit():
        QMessageBox.warning(w, "导出失败", output.errorString())
    else:
        w.statusBar().showMessage("复测报告已保存", 5000)


def preference(values, votes):
    """Change a band only on two consistent choices."""
    return tuple(max(-6, min(limit, value + (sum(pair) / 2 if abs(sum(pair)) == 2 else 0)))
                 for value, pair, limit in zip(values, (votes[::2], votes[1::2]), (6, 3), strict=True))


class Listening(QDialog):
    def __init__(self, w):
        super().__init__(w)
        self.w = w
        self.controls = preferences.controls(w)
        self.profile_key = preferences.key(w)
        self.profile = preferences.read(w)
        self.learned = None
        self.comparing = False
        self.rounds = 6
        self.stride = preferences.steps(self.profile)
        self.original = tuple(c.value() for c in self.controls)
        self.start = w.slider_pos.value()
        source = w.audition_source
        if source and (1 - self.start / 1000) * len(source["data"]) < source["fs"]:
            self.start = 0
        self.votes = []
        self.result_pair = None
        self.setWindowTitle("AutoEQ  /  偏好盲听 · " + preferences.scene(w))
        box = QVBoxLayout(self)
        self.choose = QComboBox()
        self.choose.addItems(["学习音色偏好 · 六轮", "原声与完整方案盲听 · 三轮"])
        self.choose.currentIndexChanged.connect(self.change_test)
        box.addWidget(self.choose)
        self.title = QLabel()
        box.addWidget(self.title)
        box.addWidget(QLabel("每轮从相同位置播放。两段都听过后，选择更喜欢的一段。"))
        plays = QHBoxLayout()
        box.addLayout(plays)
        for i in range(2):
            button = QPushButton(f"试听 {i + 1}")
            button.clicked.connect(lambda checked=False, n=i: self.play(n))
            plays.addWidget(button)
        stop = QPushButton("停止")
        stop.clicked.connect(w._stop_play)
        plays.addWidget(stop)
        row = QHBoxLayout()
        box.addLayout(row)
        self.buttons = []
        for i, text in enumerate(("喜欢 1", "喜欢 2", "听不出区别")):
            button = QPushButton(text)
            button.clicked.connect(lambda checked=False, n=i: self.vote(n))
            row.addWidget(button)
            self.buttons.append(button)
        self.load_button = None
        if self.profile["history"]:
            values, _ = preferences.estimate(self.profile, self.original)
            self.load_button = load = QPushButton("载入当前输出的听感档案")
            load.clicked.connect(lambda: self.finish(values))
            box.addWidget(load)
        saved = w._settings.value("listening/pair") if not self.profile["history"] and preferences.scene(w) == "日常" else None
        if saved:
            try:
                pair = tuple(float(v) for v in saved.split(","))
                if len(pair) == 2 and -6 <= pair[0] <= 6 and -6 <= pair[1] <= 3:
                    self.load_button = load = QPushButton(f"载入上次偏好到预览    低频 {pair[0]:+.1f} / 高频 {pair[1]:+.1f} dB")
                    load.clicked.connect(lambda: self.finish((pair[0], self.original[1], pair[1])))
                    box.addWidget(load)
            except (ValueError, AttributeError):
                pass
        cancel = QPushButton("退出并恢复预览")
        cancel.clicked.connect(self.reject)
        box.addWidget(cancel)
        self.timer = QTimer(self)
        self.timer.timeout.connect(self.check)
        self.reset_round()
        self.timer.start(100)

    def change_test(self, index):
        self.w._stop_play()
        set_pair(self.w, self.controls, self.original)
        self.comparing = bool(index)
        self.w._blind_comparison = self.comparing
        self.rounds = 3 if self.comparing else 6
        if self.load_button:
            self.load_button.setVisible(not self.comparing)
        self.votes.clear()
        self.reset_round()

    def reset_round(self):
        self.direction = secrets.choice((-1, 1))
        self.heard = set()
        self.playing = None
        self.title.setText(f"第 {len(self.votes) + 1} / {self.rounds} 轮    ·    随机顺序")
        for button in self.buttons:
            button.setEnabled(False)

    def play(self, n):
        w = self.w
        if w.prepare_worker and w.prepare_worker.isRunning():
            self.title.setText("音频准备中，请稍后再切换。")
            return
        self.playing = None
        w._stop_play()
        if w.play_worker:
            return
        direction = self.direction * (1 - 2 * n)
        if not self.comparing:
            values = list(self.original)
            i = len(self.votes) % 3
            values[i] += direction * self.stride[i] * 1.5
            set_pair(w, self.controls, values)
        w.slider_pos.setValue(self.start)
        self.playing = n
        self.title.setText(f"第 {len(self.votes) + 1} / {self.rounds} 轮    ·    试听 {n + 1}")
        w._play(direction > 0 if self.comparing else True)

    def check(self):
        player = self.w.play_worker
        if self.playing is None or not player or not player.isRunning():
            return
        start = round(player.total() * self.start / 1000) if self.start < 1000 else 0
        if player.position() - start >= .6 * player.fs:
            self.heard.add(self.playing)
            if len(self.heard) == 2:
                for button in self.buttons:
                    button.setEnabled(True)

    def vote(self, n):
        if len(self.heard) != 2:
            return
        self.w._stop_play()
        self.votes.append((1, -1, 0)[n] * self.direction)
        if len(self.votes) < self.rounds:
            self.reset_round()
            return
        if self.comparing:
            result = tuple(self.votes.count(i) for i in (-1, 1, 0))
            self.w._blind_result = (self.w._preview_review_key(), self.w._fir_mode, result)
            QMessageBox.information(self, "三轮盲听结果",
                f"喜欢原声 {result[0]} 次　完整方案 {result[1]} 次　无区别 {result[2]} 次\n"
                "仅代表本段音频的偏好，未修改音色或档案。")
            self.reject()
            return
        learned = preferences.learn(self.profile, self.original, self.votes)
        if not learned or not self.profile_key or self.profile_key != preferences.key(self.w):
            QMessageBox.information(self, "保留原预览", "输出已改变或没有一致偏好，本次不修改音色。")
            self.reject()
            return
        values, detail = preferences.estimate(learned, self.original)
        if QMessageBox.question(self, "保存个人偏好",
                detail + "\n\n合并当前输出的历次偏好并载入预览？不会写入系统 EQ。",
                QMessageBox.Yes | QMessageBox.No, QMessageBox.No) == QMessageBox.Yes:
            self.learned = learned
            self.finish(values)
        else:
            self.reject()

    def finish(self, pair):
        self.result_pair = pair
        self.accept()


def listen(w):
    w._stop_play()
    w._update_apo_status()
    if not w.btn_blind.isEnabled() or w._apo_state.get("enabled"):
        return
    position = w.slider_pos.value()
    dialog = Listening(w)
    visible = w.btn_settings.isChecked()
    w.btn_settings.setChecked(False)
    try:
        dialog.exec()
    finally:
        dialog.timer.stop()
        w._blind_comparison = False
        w._stop_play()
        set_pair(w, dialog.controls, dialog.result_pair or dialog.original)
        w.slider_pos.setValue(position)
        w.btn_settings.setChecked(visible)
        if dialog.learned and dialog.profile_key == preferences.key(w):
            w._settings.setValue(dialog.profile_key, json.dumps(dialog.learned))
        dialog.deleteLater()


def archive(w):
    """Portable display curves only. Never persist raw mic recordings or device identifiers."""
    m, eq = w.measurement, w.current_eq
    f = np.geomspace(max(m.get("f0", 20), 10), min(m.get("f1", 20000), m["fs"] / 2), 960)
    reference = w._response_reference(12)
    curves = {}

    def collect(name, grid, db):
        curves[name] = np.interp(f, grid, db).round(3).tolist()

    for i, point in enumerate(w.measure_points or [m]):
        name = "主听位" if not i else f"测点 {i + 1}"
        collect(name, point["f"], w._smoothed_response(point, 12) - reference)
        if point.get("channels") == 2:
            for side in ("L", "R"):
                collect(f"{name} · {side}", point["f"], w._smoothed_response(point, 12, channel=side) - reference)
    if w._repeat_measurement:
        repeat = w._repeat_measurement
        collect("主听位重复", repeat["f"], w._smoothed_response(repeat, 12) - reference)
    collect("校正预估", m["f"], w._expected_response(m, eq, 12, reference))
    collect("目标", eq["f"], eq["target"])
    info = [f"AutoEQ {__version__}    {datetime.now():%Y-%m-%d %H:%M}",
            "演示" if m.get("demo") else "实测",
            "麦克风已校准" if w.mic_calibration is not None else "麦克风未校准",
            f"1/12 倍频程 · {m['fs']} Hz · 前级 {eq['preamp']:+.1f} dB",
            f"低频比例 {w.slider_strength.value()}% · 中高频比例 {w.spin_spectral_strength.value():g}%",
            "当前预览", eq["text"]]
    if w.verify_curve:
        data = w.verify_curve
        collect("最近一次复测", data["f"], w._verified_response(12, reference))
        info.extend(["复测时配置（可能与预览不同）", data.get("summary", ""),
                     f"前级 {data.get('applied_preamp_db', 0):+.1f} dB", data.get("applied_eq_text", "")])
    return dict(format="AutoEQ.snapshot.1", f=f.tolist(), curves=curves, report="\n".join(info))


def read_archive(path):
    with Path(path).open("rb") as stream:
        raw = stream.read(2_000_001)
    if len(raw) > 2_000_000:
        raise ValueError("快照超过 2 MB。")
    obj = json.loads(raw.decode("utf-8"))
    if not isinstance(obj, dict) or obj.get("format") != "AutoEQ.snapshot.1":
        raise ValueError("不支持的快照版本。")
    grid = np.asarray(obj["f"], dtype=float)
    if (grid.shape != (960,) or not np.isfinite(grid).all() or grid[0] < 1 or grid[-1] > 100000
            or not (np.diff(grid) > 0).all()):
        raise ValueError("频率轴无效。")
    if not isinstance(obj["report"], str) or len(obj["report"]) > 100000:
        raise ValueError("快照说明无效。")
    curves = obj["curves"]
    if not isinstance(curves, dict) or not 1 <= len(curves) <= 64:
        raise ValueError("曲线数量无效。")
    for name, values in curves.items():
        db = np.asarray(values, dtype=float)
        if (not name or len(name) > 40 or "<" in name or db.shape != grid.shape
                or not np.isfinite(db).all() or np.max(np.abs(db)) > 500):
            raise ValueError("曲线数据无效。")
        curves[name] = db
    return grid, curves, obj["report"]


def save_snapshot(w):
    if not w.measurement:
        return
    path, _ = QFileDialog.getSaveFileName(w, "保存曲线和配置", f"AutoEQ-{datetime.now():%Y%m%d-%H%M%S}.json",
                                          "AutoEQ 快照 (*.json)")
    if not path:
        return
    w._recompute()
    try:
        raw = json.dumps(archive(w), ensure_ascii=False, allow_nan=False).encode("utf-8")
        file = QSaveFile(path)
        if not file.open(QIODevice.WriteOnly) or file.write(raw) != len(raw) or not file.commit():
            raise OSError(file.errorString())
        w.statusBar().showMessage("已保存曲线和配置快照", 5000)
    except (OSError, ValueError) as exc:
        QMessageBox.warning(w, "无法保存快照", str(exc))


def compare(w):
    path, _ = QFileDialog.getOpenFileName(w, "打开快照对比", "", "AutoEQ 快照 (*.json)")
    if not path:
        return
    try:
        grid, curves, report = read_archive(path)
    except (OSError, ValueError, TypeError, KeyError, OverflowError, RecursionError) as exc:
        QMessageBox.warning(w, "快照读取失败", str(exc))
        return
    box = QDialog(w)
    box.setWindowTitle("历史快照 · 只读")
    layout = QVBoxLayout(box)
    text = QPlainTextEdit()
    text.setReadOnly(True)
    text.setPlainText(report)
    layout.addWidget(text)
    choose = QComboBox()
    choose.addItems(list(curves))
    layout.addWidget(choose)
    show = QPushButton("叠加为参考曲线")
    show.clicked.connect(box.accept)
    layout.addWidget(show)
    box.resize(530, 420)
    if box.exec():
        name = choose.currentText()
        w.ref_data = dict(name=name, f=grid, db=curves[name])
        w.plot_resp.set_ref(grid, curves[name])
        w.lbl_ref.setText(f"历史 · {name}")
        w.btn_clear_ref.setEnabled(True)
    box.deleteLater()
