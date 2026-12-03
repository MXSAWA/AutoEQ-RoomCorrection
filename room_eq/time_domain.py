"""Impulse and spectral decay diagnostics for the selected measurement."""

from __future__ import annotations

import numpy as np
import pyqtgraph as pg
from PySide6.QtCore import QRectF, QSignalBlocker, Qt
from PySide6.QtWidgets import QGridLayout, QLabel, QPushButton, QStackedWidget, QVBoxLayout, QWidget

from . import dsp, tuning
from .theme import current_colors
from .widgets import COLORS, FrequencyAxis, SelectBox, apply_plot_theme, recolor_curve


class TimeDomainPanel(QWidget):
    def __init__(self, parent=None):
        super().__init__(parent)
        self._points = ()
        self._eq = None
        self._verified = None
        self._plot_key = None
        self._heatmap = None

        layout = QVBoxLayout(self)
        layout.setContentsMargins(14, 12, 14, 12)
        controls = QGridLayout()
        self.point = SelectBox()
        self.channel = SelectBox()
        self.view = SelectBox()
        self.view.addItems(("低频衰减谱", "脉冲响应"))
        self.stage = SelectBox()
        self.stage.addItems(("原始测量", "EQ 预估", "系统复测"))
        self.window_ms = SelectBox()
        for duration in (160, 320, 500):
            self.window_ms.addItem(f"{duration} ms", duration)
        self.window_ms.setCurrentIndex(1)
        self.window_ms.setToolTip("较长的分析窗能更清楚地区分相邻的低频峰。")
        for index, (label, control) in enumerate((
            ("测点", self.point), ("声道", self.channel), ("图表", self.view),
            ("曲线", self.stage), ("分析窗", self.window_ms),
        )):
            row, column = divmod(index, 2)
            caption = QLabel(label)
            caption.setBuddy(control)
            control.setAccessibleName(label)
            controls.addWidget(caption, row, 2 * column)
            controls.addWidget(control, row, 2 * column + 1)
        controls.setColumnStretch(1, 1)
        controls.setColumnStretch(3, 1)
        self.back_button = QPushButton("返回频响")
        controls.addWidget(self.back_button, 2, 2, 1, 2)
        layout.addLayout(controls)

        self.charts = QStackedWidget()
        layout.addWidget(self.charts, 1)
        self.empty = QLabel("完成一次扫频后，即可查看该测点的脉冲和低频拖尾。")
        self.empty.setAlignment(Qt.AlignCenter)
        self.empty.setWordWrap(True)
        self.charts.addWidget(self.empty)

        frequency_axis = FrequencyAxis(orientation="bottom")
        frequency_axis.setLogMode(True)
        frequency_axis.enableAutoSIPrefix(False)
        self.decay_plot = pg.PlotWidget(axisItems={"bottom": frequency_axis})
        self.decay_plot.setLabel("bottom", "频率", units="Hz")
        self.decay_plot.setLabel("left", "峰值后时间", units="ms")
        self.decay_plot.getAxis("left").enableAutoSIPrefix(False)
        self.decay_plot.getViewBox().invertY(True)
        self.decay_image = pg.ImageItem(axisOrder="row-major")
        self.decay_plot.addItem(self.decay_image)
        cursor_pen = pg.mkPen("#a0d6e5", style=Qt.DashLine)
        self.decay_cursor = [pg.InfiniteLine(angle=angle, pen=cursor_pen) for angle in (90, 0)]
        for cursor in self.decay_cursor:
            cursor.setZValue(10)
            self.decay_plot.addItem(cursor, ignoreBounds=True)
            cursor.hide()
        color_map = pg.ColorMap([0, .28, .58, .82, 1], current_colors()["decay"])
        self.color_bar = pg.ColorBarItem(values=(-50, 0), colorMap=color_map, label="相对电平 dB", interactive=False)
        self.color_bar.setImageItem(self.decay_image, insert_in=self.decay_plot.getPlotItem())
        self.charts.addWidget(self.decay_plot)

        self.impulse_plot = pg.PlotWidget()
        self.impulse_plot.setLabel("bottom", "相对时间", units="ms")
        self.impulse_plot.setLabel("left", "相对幅度")
        self.impulse_plot.getAxis("bottom").enableAutoSIPrefix(False)
        self.impulse_plot.showGrid(x=True, y=True, alpha=.2)
        self.impulse_legend = self.impulse_plot.addLegend(offset=(12, 12), colCount=3)
        self.impulse_curves = [
            self.impulse_plot.plot(name=name, pen=pg.mkPen(COLORS[color], width=1.3, style=style))
            for name, color, style in (
                ("原始", "smooth", Qt.SolidLine), ("EQ 预估", "corr", Qt.DashLine), ("系统复测", "verify", Qt.SolidLine),
            )
        ]
        self.charts.addWidget(self.impulse_plot)
        self.note = QLabel()
        self.note.setObjectName("hint")
        self.note.setWordWrap(True)
        layout.addWidget(self.note)
        self.readout = QLabel(" ")
        self.readout.setObjectName("hint")
        layout.addWidget(self.readout)
        self.decay_plot.scene().sigMouseMoved.connect(self._read_decay)
        self.point.currentIndexChanged.connect(self._update_channels)
        for control in (self.channel, self.view, self.stage, self.window_ms):
            control.currentIndexChanged.connect(self._render)
        self._update_channels()
        self.apply_theme(current_colors())

    def apply_theme(self, colors):
        for plot in (self.decay_plot, self.impulse_plot):
            apply_plot_theme(plot, colors)
        self.color_bar.setColorMap(pg.ColorMap([0, .28, .58, .82, 1], colors["decay"]))
        axis = self.color_bar.getAxis("right")
        axis.setPen(colors["fg"])
        axis.setTextPen(colors["fg"])
        for cursor in self.decay_cursor:
            cursor.setPen(colors["cursor"], style=Qt.DashLine)
        for curve, token in zip(self.impulse_curves, ("smooth", "corr", "verify"), strict=True):
            recolor_curve(curve, colors[token])

    def set_measurements(self, points, eq, verified):
        keep_point = bool(points and self._points and points[0][1] is self._points[0][1])
        index = self.point.currentIndex() if keep_point else 0
        self._points = points
        self._eq = eq
        self._verified = verified
        with QSignalBlocker(self.point):
            self.point.clear()
            self.point.addItems([label for label, _ in points])
            self.point.setCurrentIndex(min(index, len(points) - 1))
        self._update_channels()

    def _update_channels(self):
        point_index = self.point.currentIndex()
        point = self._points[point_index][1] if point_index >= 0 else {}
        impulses = point.get("impulses", ())
        channel = self.channel.currentIndex()
        names = ("左声道", "右声道") if len(impulses) == 2 else ("单路输出",)
        with QSignalBlocker(self.channel):
            self.channel.clear()
            if impulses:
                self.channel.addItems(names)
                self.channel.setCurrentIndex(max(0, min(channel, len(names) - 1)))
        self.point.setEnabled(bool(self._points))
        self.channel.setEnabled(len(impulses) > 1)
        self._render()

    def _render(self):
        self._heatmap = None
        self.readout.setText(" ")
        for cursor in self.decay_cursor:
            cursor.hide()
        impulse_view = self.view.currentIndex() == 1
        channel_index = self.channel.currentIndex()
        self.view.setEnabled(channel_index >= 0)
        self.stage.setEnabled(not impulse_view and channel_index >= 0)
        self.window_ms.setEnabled(not impulse_view and channel_index >= 0)
        if channel_index < 0:
            self.charts.setCurrentWidget(self.empty)
            self.empty.setText("当前测点缺少脉冲响应，请重新扫频。" if self._points
                               else "完成一次扫频后，即可查看该测点的脉冲和低频拖尾。")
            self.note.clear()
            return
        point_index = self.point.currentIndex()
        point = self._points[point_index][1]
        fs = point["fs"]
        impulses = point["impulses"]
        measured = impulses[channel_index]
        origin = int(np.argmax(np.abs(measured)))
        channel = ("L", "R")[channel_index] if len(impulses) == 2 else "all"

        model = self._eq
        if model and channel == "all" and (
            any(model["balance_db"]) or any(model.get("delay_ms", ()))
            or model.get("polarity", (1, 1)) != (1, 1)
            or any(band.channel != "all" for band in model["filters"])
        ):
            model = None
        check = self._verified if point_index == 0 else None
        measured_again = check.get("impulses", ()) if check and check["fs"] == fs else ()
        has_verify = channel_index < len(measured_again)
        for index, enabled in ((1, bool(model)), (2, has_verify)):
            self.stage.model().item(index).setEnabled(enabled)
        if not self.stage.model().item(self.stage.currentIndex()).isEnabled():
            with QSignalBlocker(self.stage):
                self.stage.setCurrentIndex(0)

        selected = self.stage.currentIndex()
        predicted = tuning.predict_impulse(measured, model, fs, channel) if model and (impulse_view or selected == 1) else None
        verified = None
        verified_origin = 0
        if has_verify and (impulse_view or selected == 2):
            verified = measured_again[channel_index] * 10 ** (-check.get("applied_preamp_db", 0.0) / 20)
            verified_origin = int(np.argmax(np.abs(verified)))
        key = (id(point), channel_index, impulse_view)
        if impulse_view:
            self._draw_impulses(fs, (measured, predicted, verified), (origin, origin, verified_origin), key)
            if predicted is not None and np.any(model["gains"]):
                self.note.setText(self.note.text() + "宽带 EQ 使用试听用的 FIR 近似。")
        else:
            signals = (measured, predicted, verified)
            origins = (origin, origin, verified_origin)
            self._draw_decay(point, signals[0], signals[selected], origins[0], origins[selected], selected, key)
        if (
            verified is not None and model and check.get("applied_eq_text") is not None
            and (check["applied_eq_text"], check["applied_preamp_db"]) != (model["text"], model["preamp"])
            and self.charts.currentWidget() is not self.empty
        ):
            self.note.setText(self.note.text() + "复测使用当时已应用的方案。")

    def _draw_impulses(self, fs, signals, origins, key):
        reference = max(float(np.max(np.abs(signals[0]))), 1e-12)
        self.impulse_legend.clear()
        for curve, samples, origin in zip(self.impulse_curves, signals, origins, strict=True):
            if samples is None:
                curve.clear()
                continue
            # Retain native points for the first 250 ms, where early reflections are inspected.
            stop = min(len(samples), origin + round(fs * .25))
            time = (np.arange(stop) - origin) * 1000 / fs
            curve.setData(time, samples[:stop] / reference)
            self.impulse_legend.addItem(curve, curve.name())
        if key != self._plot_key:
            self.impulse_plot.setRange(xRange=(-5, 100), yRange=(-1.15, 1.15), padding=0)
            self._plot_key = key
        self.charts.setCurrentWidget(self.impulse_plot)
        self.note.setText("0 ms 对齐各次测量的主脉冲峰。幅度以原始测量为参考。")

    def _draw_decay(self, point, measured, selected, origin, selected_origin, stage, key):
        fs = point["fs"]
        low = max(20, point.get("f0", 20))
        high = min(300, point.get("f1", 300), fs / 2)
        window_ms = self.window_ms.currentData()
        # Leave a complete analysis window after the last visible slice.
        stop = min(400, 1000 * min(len(measured) - origin, len(selected) - selected_origin) / fs - window_ms)
        if high <= low or stop <= 20:
            self.empty.setText("扫频范围或脉冲长度不足，无法绘制低频衰减谱。")
            self.charts.setCurrentWidget(self.empty)
            self.note.clear()
            return
        frequencies = np.geomspace(low, high, 144)
        times = np.linspace(0, stop, 33)
        initial_valid = tuning.trusted_bins(frequencies, point.get("snr"), low, high)
        valid = initial_valid.copy()
        if stage == 2:
            valid &= tuning.trusted_bins(frequencies, self._verified.get("snr"),
                                         self._verified.get("f0", low), self._verified.get("f1", high))
        if not valid.any():
            self.empty.setText("没有低频频段通过信噪比检查。")
            self.charts.setCurrentWidget(self.empty)
            self.note.clear()
            return
        levels = dsp.spectral_decay(selected, fs, selected_origin, frequencies, times, window_ms=window_ms)
        reference_slice = levels[0] if stage == 0 else dsp.spectral_decay(
            measured, fs, origin, frequencies, [0], window_ms=window_ms
        )[0]
        levels -= reference_slice[initial_valid].max()
        levels[:, ~valid] = np.nan
        x = np.log10(frequencies)
        dx, dt = x[1] - x[0], times[1] - times[0]
        self.decay_image.setImage(levels, autoLevels=False, levels=(-50, 0))
        self.decay_image.setRect(QRectF(x[0] - dx / 2, -dt / 2, x[-1] - x[0] + dx, stop + dt))
        self._heatmap = (x, times, levels)
        key = (*key, stop)
        if key != self._plot_key:
            self.decay_plot.setRange(xRange=(x[0], x[-1]), yRange=(0, stop), padding=0)
            ticks = (20, 30, 40, 50, 60, 80, 100, 150, 200, 300)
            self.decay_plot.getAxis("bottom").setTicks([[(np.log10(hz), str(hz)) for hz in ticks if low <= hz <= high]])
            self._plot_key = key
        self.charts.setCurrentWidget(self.decay_plot)
        note = "各曲线共用原始测量的色标。持续较亮的频段可能有低频拖尾。"
        if stage == 1 and np.any(self._eq["gains"]):
            note += "宽带 EQ 使用试听用的 FIR 近似，请以复测为准。"
        self.note.setText(note)

    def _read_decay(self, scene_pos):
        view = self.decay_plot.getViewBox()
        if self._heatmap is None or not view.sceneBoundingRect().contains(scene_pos):
            self.readout.setText(" ")
            for cursor in self.decay_cursor:
                cursor.hide()
            return
        x, times, levels = self._heatmap
        cursor = view.mapSceneToView(scene_pos)
        ix = int(np.argmin(np.abs(x - cursor.x())))
        iy = int(np.argmin(np.abs(times - cursor.y())))
        level = levels[iy, ix]
        db = f"{level:.1f} dB" if np.isfinite(level) else "信噪比不足"
        for line, value in zip(self.decay_cursor, (x[ix], times[iy]), strict=True):
            line.setValue(value)
            line.show()
        self.readout.setText(f"{10 ** x[ix]:.1f} Hz · {times[iy]:.0f} ms · {db}")
