"""Local acoustic tools. Does not write Equalizer APO settings."""
import csv
import io
import json

import numpy as np
import pyqtgraph as pg
from PySide6.QtCore import Qt, QPointF, QRectF, QSaveFile, QIODevice
from PySide6.QtGui import QColor, QPainter, QPen
from PySide6.QtWidgets import (QDialog, QFileDialog, QGridLayout, QHBoxLayout, QLabel, QMessageBox,
                               QPushButton, QTabWidget, QVBoxLayout, QWidget, QTextBrowser, QSizePolicy)

from . import acoustics, review
from .theme import current_colors
from .widgets import FrequencyAxis, SelectBox, StepSpinBox, apply_plot_theme

PHASES = {"standard": "标准", "minimum": "最小相位", "mixed": "混合相位", "linear": "线性相位"}


def hint(layout, text=""):
    label = QLabel(text)
    label.setWordWrap(True)
    label.setSizePolicy(QSizePolicy.Preferred, QSizePolicy.Maximum)
    label.setObjectName("hint")
    layout.addWidget(label)
    return label


def chart(layout):
    plot = pg.PlotWidget(axisItems={"bottom": FrequencyAxis(orientation="bottom")})
    apply_plot_theme(plot, current_colors())
    plot.showGrid(x=True, y=True, alpha=.2)
    plot.setMinimumHeight(160)
    layout.addWidget(plot, 1)
    return plot


def save_bytes(parent, name, kind, data):
    path, _ = QFileDialog.getSaveFileName(parent, "导出", name, kind)
    if not path:
        return
    file = QSaveFile(path)
    if not file.open(QIODevice.WriteOnly) or file.write(data) != len(data) or not file.commit():
        QMessageBox.warning(parent, "导出失败", file.errorString())
    else:
        QMessageBox.information(parent, "已导出", path)


class RoomMap(QWidget):
    def __init__(self, panel):
        super().__init__()
        self.panel = panel
        self.active = None
        self.setMinimumSize(270, 280)
        self.setMouseTracking(True)

    def area(self):
        width, depth = self.panel.values()[:2]
        scale = min((self.width() - 48) / width, (self.height() - 56) / depth)
        return QRectF((self.width() - width * scale) / 2, (self.height() - depth * scale) / 2,
                      width * scale, depth * scale)

    def points(self):
        w, d, _, x1, y1, x2, y2, x, y, *_ = self.panel.values()
        r = self.area()
        return [QPointF(r.left() + a * r.width() / w, r.top() + b * r.height() / d)
                for a, b in ((x1, y1), (x2, y2), (x, y))]

    def paintEvent(self, event):
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        c = current_colors()
        r = self.area()
        p.fillRect(r, QColor(c["field"]))
        p.setPen(QPen(QColor(c["border"]), 1))
        p.drawRect(r)
        for i in range(1, 10):
            x, y = r.x() + i * r.width() / 10, r.y() + i * r.height() / 10
            p.drawLine(QPointF(x, r.top()), QPointF(x, r.bottom()))
            p.drawLine(QPointF(r.left(), y), QPointF(r.right(), y))
        p.setPen(QColor(c["muted"]))
        p.drawText(QRectF(r.left(), r.top() - 25, r.width(), 20), Qt.AlignCenter, "前墙")
        pts = self.points()
        p.setPen(QPen(QColor(c["smooth"]), 1.5, Qt.DashLine))
        for point in pts[:2]:
            p.drawLine(point, pts[2])
        for pt, label, key in zip(pts, ("L", "R", "听"), ("left", "right", "smooth")):
            p.setPen(QColor(c[key]))
            p.setBrush(QColor(c["panel"]))
            p.drawEllipse(pt, 15, 15)
            p.drawText(QRectF(pt.x()-15, pt.y()-15, 30, 30), Qt.AlignCenter, label)
        p.end()

    def mousePressEvent(self, event):
        if event.button() == Qt.LeftButton:
            self.active = next((i for i, pt in enumerate(self.points())
                                if (event.position() - pt).manhattanLength() <= 23), None)

    def mouseMoveEvent(self, event):
        if self.active is None:
            return
        r = self.area()
        for j, fraction in enumerate(((event.position().x() - r.left()) / r.width(),
                                      (event.position().y() - r.top()) / r.height())):
            size = self.panel.fields[j].value()
            self.panel.fields[3 + self.active * 2 + j].setValue(np.clip(size * fraction, .05, size - .05))

    def mouseReleaseEvent(self, event):
        self.active = None


class Placement(QWidget):
    def __init__(self, w, evidence):
        super().__init__()
        self.w = w
        self.peaks = []
        if evidence is not None:
            f = evidence.frequencies
            error = np.max(evidence.original - evidence.target, axis=0)
            maxima = np.flatnonzero((error[1:-1] > error[:-2]) & (error[1:-1] >= error[2:])) + 1
            for i in maxima[np.argsort(error[maxima])[::-1]]:
                if (30 <= f[i] <= 200 and evidence.valid[i] and error[i] >= 3
                        and all(abs(np.log2(f[i] / p)) > .15 for p in self.peaks)):
                    self.peaks.append(f[i])
                    if len(self.peaks) == 4:
                        break
        layout = QVBoxLayout(self)
        hint(layout, "拖动 L、R 和听位，或填写到左墙和前墙的距离。初始值为示例，请先按实际尺寸修改。")
        body = QHBoxLayout()
        layout.addLayout(body, 4)
        self.map = RoomMap(self)
        body.addWidget(self.map, 4)
        grid = QGridLayout()
        body.addLayout(grid, 5)
        self.fields = []
        defaults = [4, 5, 2.8, .9, .7, 3.1, .7, 2, 2.6, 1.1, 1.1]
        try:
            saved = json.loads(w._settings.value("lab/room", "[]"))
            if len(saved) == 11 and all(type(x) in (int, float) and .05 <= x <= 30 for x in saved):
                defaults = saved
        except (TypeError, ValueError):
            pass
        labels = ("宽", "深", "高", "左箱 X", "左箱 Y", "右箱 X", "右箱 Y", "听位 X", "听位 Y", "音箱高度", "耳高")
        for i, label in enumerate(labels):
            spin = StepSpinBox()
            spin.setRange(1 if i < 3 else .05, 30)
            spin.setDecimals(2)
            spin.setSuffix(" m")
            spin.setSingleStep(.05)
            spin.setValue(defaults[i])
            spin.valueChanged.connect(self.refresh)
            self.fields.append(spin)
            row, col = ((0, 0), (0, 2), (1, 0), (2, 0), (2, 2), (3, 0), (3, 2),
                        (4, 0), (4, 2), (1, 2), (5, 0))[i]
            grid.addWidget(QLabel(label), row, col)
            grid.addWidget(spin, row, col + 1)
        self.save = QPushButton("在本机记住房间")
        self.save.clicked.connect(lambda: w._settings.setValue("lab/room", json.dumps(self.values())))
        grid.addWidget(self.save, 5, 2, 1, 2)
        self.report = QLabel()
        self.report.setWordWrap(True)
        self.report.setSizePolicy(QSizePolicy.Preferred, QSizePolicy.Maximum)
        layout.addWidget(self.report)
        hint(layout, "按矩形房间、343 m/s 计算，未考虑吸声和家具。预测只用来选复测位置，不直接生成 EQ 或延迟。")
        self.refresh()

    def values(self):
        return [s.value() for s in self.fields]

    def refresh(self):
        self.map.update()
        v = self.values()
        args = v[:3], (v[3:5], v[5:7]), v[7:9], v[9], v[10]
        try:
            distances, modes, paths = acoustics.placement(*args)
            offset = acoustics.suggest_seat(*args, self.peaks)
        except ValueError as exc:
            self.report.setText(str(exc))
            self.save.setEnabled(False)
            return
        self.save.setEnabled(True)
        strongest = sorted(modes, key=lambda row: -round(row[1], 5))[:4]
        modes_text = "　".join(f"{'宽深高'[axis]}{n} 阶 {f:.1f}" for f, _, axis, n in strongest)
        peak_text = " / ".join(f"{f:.0f}" for f in self.peaks) or "未检出或暂无测量"
        if (self.w.measurement or {}).get("demo"):
            peak_text += "（演示）"
        suggestion = "保留当前听位作对照" if not offset else f"试向{'后' if offset > 0 else '前'}移动 {abs(offset)*100:.0f} cm 后复测"
        self.report.setText(
            f"直达距离　左 {distances[0]:.2f} m　右 {distances[1]:.2f} m　右减左 {(distances[1]-distances[0])*1000/343:+.2f} ms\n"
            f"预测轴向模态（Hz）　{modes_text}\n前墙首次抵消预测　左 {paths[2,0]:.0f} Hz　右 {paths[2,1]:.0f} Hz\n"
            f"主听位原始超目标峰（Hz）　{peak_text}　·　{suggestion}")


class Impulses(QWidget):
    def __init__(self, w):
        super().__init__()
        layout = QVBoxLayout(self)
        row = QHBoxLayout()
        layout.addLayout(row)
        self.source, self.view = SelectBox(), SelectBox()
        self.inputs = []
        for name, point in [("主听位", w.measurement), *[(f"测点 {i}", p) for i, p in enumerate(w.measure_points[1:], 2)],
                            ("原位重复", w._repeat_measurement), ("复测", w.verify_curve)]:
            if point is None:
                continue
            irs = point.get("impulses") or ()
            for i, ir in enumerate(irs):
                self.inputs.append((ir, point["fs"]))
                self.source.addItem(name + ((" · 左", " · 右")[i] if len(irs) == 2 else ""))
        for name, key in (("早期反射 ETC", "etc"), ("能量衰减", "decay"), ("相位", "phase"), ("群延迟", "group")):
            self.view.addItem(name, key)
        row.addWidget(self.source)
        row.addWidget(self.view)
        self.plot = chart(layout)
        self.note = hint(layout)
        hint(layout, "以各自脉冲峰值为时间零点。相位为包裹相位，弱信号频点留空。衰减基于加窗脉冲，仅供参考，不能替代标准混响测量。")
        self.idx = -1
        self.source.currentIndexChanged.connect(self.refresh)
        self.view.currentIndexChanged.connect(self.refresh)
        self.refresh()

    def refresh(self):
        self.plot.clear()
        i = self.source.currentIndex()
        if i < 0:
            self.note.setText("需要包含脉冲响应的测量或工程。")
            return
        if i != self.idx:
            try:
                self.metrics = acoustics.impulse_metrics(*self.inputs[i])
            except ValueError as exc:
                self.note.setText(str(exc))
                return
            self.idx = i
        key = self.view.currentData()
        x, y = self.metrics[key]
        spectral = key in ("phase", "group")
        mask = (x >= 20) & (x <= 20000) if spectral else (x >= -5) & (x <= (80 if key == "etc" else 1500))
        self.plot.setLogMode(x=spectral, y=False)
        self.plot.setLabel("bottom", "频率 / Hz" if spectral else "时间 / ms")
        self.plot.setLabel("left", {"phase": "相位 / °", "group": "群延迟 / ms"}.get(key, "相对电平 / dB"))
        self.plot.plot(x[mask], y[mask], pen=pg.mkPen(current_colors()["smooth"], width=1.5), connect="finite")
        self.plot.autoRange()
        self.note.setText("　　".join(name + ("  数据不足" if value is None else f"  {value:.3f} s")
                                    for name, value in zip(("宽带 EDT", "宽带 T20 外推"), self.metrics["estimates"])))


class Convolution(QWidget):
    def __init__(self, w):
        super().__init__()
        self.w = w
        self.eq = w.current_eq
        layout = QVBoxLayout(self)
        row = QHBoxLayout()
        layout.addLayout(row)
        self.mode, self.rate = SelectBox(), SelectBox()
        for key, label in PHASES.items():
            self.mode.addItem(label, key)
        self.mode.setCurrentIndex(self.mode.findData(w._fir_mode))
        for rate in (44100, 48000, 88200, 96000, 192000):
            self.rate.addItem(f"{rate} Hz", rate)
        self.rate.setCurrentIndex(max(0, self.rate.findData((w.measurement or {}).get("fs", 48000))))
        row.addWidget(self.mode)
        row.addWidget(QLabel("导出采样率"))
        row.addWidget(self.rate)
        self.plot = chart(layout)
        self.plot.setLogMode(x=True)
        self.plot.setLabel("bottom", "频率 / Hz")
        self.plot.setLabel("left", "校正增益 / dB")
        self.note = hint(layout)
        hint(layout, "最小相位减少前振铃。混合相位在低频保留更多最小相位特征，高频逐渐转为线性相位。线性相位引入固定延时。"
                     "仅控制滤波器相位，不反演房间。B 试听按输出采样率计算并匹配响度，系统 EQ 仍用标准方案。")
        hint(layout, "导出为左右独立的立体声浮点 WAV，含前级、声道延迟、电平和极性。外部卷积器请匹配采样率并关闭重复校正。")
        buttons = QHBoxLayout()
        layout.addLayout(buttons)
        self.export = QPushButton("导出卷积 WAV")
        self.export.clicked.connect(self.write)
        self.use = QPushButton("用于本次 B 试听")
        self.use.setObjectName("primary")
        self.use.clicked.connect(self.activate)
        buttons.addWidget(self.export)
        buttons.addWidget(self.use)
        self.mode.currentIndexChanged.connect(self.refresh)
        self.rate.currentIndexChanged.connect(self.refresh)
        self.refresh()

    def refresh(self):
        mode, fs = self.mode.currentData(), self.rate.currentData()
        self.plot.clear()
        self.export.setEnabled(False)
        self.use.setEnabled(mode == "standard")
        if mode == "standard":
            self.note.setText("标准模式沿用参数均衡和宽带 EQ。选择其他相位模式可查看卷积曲线并导出。")
            return
        if not self.eq or not self.eq["quality_ok"] or self.w.chk_spatial_experiment.isChecked():
            self.note.setText("请先生成有效校正并关闭声像实验。")
            return
        try:
            kernel = acoustics.design(self.eq, fs, mode)
            self.result, gain = acoustics.export_kernel(kernel, fs, self.eq)
        except ValueError as exc:
            self.note.setText(str(exc))
            return
        n = 2 * (len(kernel.samples) - 1)
        f = np.fft.rfftfreq(n, 1 / fs)
        mask = (f >= 20) & (f <= 20000)
        colors = current_colors()
        for key, h in zip(("left", "right"), self.result.samples.T):
            y = 20 * np.log10(np.maximum(abs(np.fft.rfft(h, n)), 1e-8))
            self.plot.plot(f[mask], y[mask], pen=pg.mkPen(colors[key], width=2))
        self.plot.autoRange()
        self.note.setText(f"左右声道 · {len(h)} 抽头　导出公共延时 {1000*self.result.latency/fs:.2f} ms　"
                          f"前级 {gain:+.2f} dB　·　曲线含前级")
        self.use.setEnabled((self.w._sel_out_spec() or {}).get("channels", 0) >= 2)
        self.use.setToolTip("请先选择立体声输出。" if not self.use.isEnabled() else "仅改变应用内 B 试听。")
        self.export.setEnabled(not (self.w.measurement or {}).get("demo"))

    def write(self):
        import soundfile as sf
        buf = io.BytesIO()
        fs = self.rate.currentData()
        sf.write(buf, self.result.samples, fs, format="WAV", subtype="FLOAT")
        save_bytes(self, f"AutoEQ-{self.mode.currentData()}-{fs}.wav", "卷积响应 (*.wav)", buf.getvalue())

    def activate(self):
        self.w._stop_play()
        self.w._fir_mode = self.mode.currentData()
        self.w._play_cache.clear()
        self.w._refresh_apo_ui()
        self.window().accept()
        self.w._open_workbench_stage("audition")


def report_rows(e):
    if not e:
        return []
    rows, _ = review.diagnostics(e)
    return [["指标", "原始 dB", "预估 dB", "复测 dB"], *rows]


def export_report(w, e, votes):
    buf = io.StringIO()
    writer = csv.writer(buf)
    writer.writerows(report_rows(e))
    writer.writerow([])
    writer.writerow(["状态", e.status, "可信频点占比", f"{e.valid.mean():.2%}"])
    if votes:
        writer.writerow(["三轮偏好", "原声", "完整方案", "无区别"])
        writer.writerow(["次数", *votes])
    save_bytes(w, "AutoEQ-metrics.csv", "指标表 (*.csv)", buf.getvalue().encode("utf-8-sig"))


def open_lab(w):
    w._recompute()
    dialog = QDialog(w)
    dialog.resize(890, min(650, w.screen().availableGeometry().height() - 70))
    dialog.setWindowTitle("AutoEQ  /  声学实验室")
    layout = QVBoxLayout(dialog)
    tabs = QTabWidget()
    layout.addWidget(tabs)
    verified = w.verify_curve or {}
    e = verified.get("evidence") if (w._verification_matches_preview()
        and verified.get("target_snapshot") == review.snapshot(w)) else None
    e = e or review.evaluate(w)
    tabs.addTab(Placement(w, e), "摆位助手")
    tabs.addTab(Impulses(w), "时域与相位")
    tabs.addTab(Convolution(w), "FIR 卷积")
    results = QWidget()
    summary = QVBoxLayout(results)
    text = QTextBrowser()
    summary.addWidget(text)
    votes = None
    if w._blind_result and w._blind_result[:2] == (w._preview_review_key(), w._fir_mode):
        votes = w._blind_result[2]
    if e:
        rows = report_rows(e)
        report = ["<h2>主听位 · " + e.status + "</h2>", '<table width="100%" cellpadding="6">']
        for row in rows:
            report.append("<tr>" + "".join(f"<td>{s}</td>" for s in row) + "</tr>")
        report.append("</table>")
        if e.observed is not None:
            delta = e.score(e.original).mean() - e.score(e.observed).mean()
            report.append(f"<h3>各声道平均目标偏差变化　{delta:+.2f} dB（正值表示减小）</h3>")
        report.append(f"<p>纳入 {e.valid.sum()} / {len(e.valid)} 个对数频点 · 1/12 倍频程。"
                      "只评估频响，不能代替盲听。横线表示无匹配复测。</p>")
        if votes:
            report.append(f"<h3>三轮盲听 · {PHASES[w._fir_mode]}</h3>"
                          f"原声 {votes[0]} 次 · 完整方案 {votes[1]} 次 · 无区别 {votes[2]} 次")
        else:
            report.append("<p>可在「试听 → 偏好盲听」选择原声对比，查看本方案的三轮投票。</p>")
        text.setHtml("".join(report))
    else:
        text.setPlainText("先完成有效测量。分声道方案需要分别测量左、右声道。")
    button = QPushButton("导出匿名指标 CSV")
    button.setEnabled(bool(e) and not (w.measurement or {}).get("demo"))
    button.clicked.connect(lambda: export_report(dialog, e, votes))
    summary.addWidget(button)
    hint(summary, "导出仅含指标和数值，不包含设备名、工程路径、录音或用户标识。不会自动上传。")
    tabs.addTab(results, "校正成果")
    close = QPushButton("关闭")
    close.clicked.connect(dialog.reject)
    layout.addWidget(close, 0, Qt.AlignRight)
    dialog.exec()
    dialog.deleteLater()
