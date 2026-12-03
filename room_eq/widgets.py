"""AutoEQ 的绘图和界面控件。"""

from __future__ import annotations

import numpy as np
import pyqtgraph as pg
from PySide6.QtCore import QEasingCurve, QEvent, QPointF, QRect, QRectF, QSize, Qt, Signal, QVariantAnimation
from PySide6.QtGui import QBrush, QColor, QFont, QLinearGradient, QPainter, QPainterPath, QPen, QRadialGradient
from PySide6.QtWidgets import (
    QCheckBox, QComboBox, QDialog, QDialogButtonBox, QDoubleSpinBox, QFormLayout, QGridLayout, QLabel,
    QMenu, QPushButton, QSizePolicy, QStyle, QStyleOptionButton, QStyleOptionComboBox, QStyleOptionSpinBox,
    QStylePainter, QWidget,
)

from .theme import THEMES, current_colors

COLORS = THEMES["dark"]

# 让所有图表跟随应用的深色主题
pg.setConfigOptions(
    background=COLORS["bg"], foreground=COLORS["fg"], antialias=True
)


def recolor_curve(curve, color):
    pen = pg.mkPen(curve.opts["pen"])
    pen.setColor(QColor(color))
    curve.setPen(pen)


def apply_plot_theme(plot, colors):
    plot.setBackground(colors["bg"])
    for axis in (plot.getAxis("left"), plot.getAxis("bottom")):
        axis.setPen(colors["fg"])
        axis.setTextPen(colors["fg"])
        axis.setTickPen(colors["zero"])
    legend = plot.getPlotItem().legend
    if legend is not None:
        legend.setBrush(colors["panel"])
        legend.setPen(colors["border"])
        legend.setLabelTextColor(colors["text"])
        for _, label in legend.items:
            label.setText(label.text)


def _downsample(f: np.ndarray, y: np.ndarray, n: int = 6000):
    first = np.searchsorted(f, 0, side="right")
    f, y = f[first:], y[first:]
    if len(y) <= n:
        return f, y
    # Preserve native FFT bins in the bass, where room peaks are inspected.
    bass_end = min(np.searchsorted(f, 500), n // 2)
    idx = np.r_[np.arange(bass_end), np.linspace(bass_end, len(y) - 1, n - bass_end, dtype=int)]
    return f[idx], y[idx]


class SelectBox(QComboBox):
    """Keep the dropdown indicator and selected item legible at compact widths."""

    def paintEvent(self, event):
        option = QStyleOptionComboBox()
        self.initStyleOption(option)
        painter = QStylePainter(self)
        picker = QStyle.ComplexControl.CC_ComboBox
        arrow_control = QStyle.SubControl.SC_ComboBoxArrow
        text_rect = self.style().subControlRect(picker, option, QStyle.SubControl.SC_ComboBoxEditField, self)
        arrow_rect = self.style().subControlRect(picker, option, arrow_control, self)
        icon_width = 0 if option.currentIcon.isNull() else option.iconSize.width() + 4
        option.currentText = option.fontMetrics.elidedText(option.currentText, Qt.ElideRight, text_rect.width() - icon_width - 2)
        option.subControls &= ~arrow_control
        painter.drawComplexControl(picker, option)
        painter.drawControl(QStyle.ControlElement.CE_ComboBoxLabel, option)

        x, y = QRectF(arrow_rect).center().toTuple()
        arrow = QPainterPath(QPointF(x - 3.5, y - 1.5))
        arrow.lineTo(x, y + 2)
        arrow.lineTo(x + 3.5, y - 1.5)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        colors = current_colors()
        painter.setPen(QPen(QColor(colors["text" if self.isEnabled() else "disabled"]), 1.5,
                            Qt.SolidLine, Qt.RoundCap, Qt.RoundJoin))
        painter.drawPath(arrow)


class QuickAdjustButton(QPushButton):
    """Open a settings section with a native disclosure indicator."""

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setObjectName("quickAdjust")
        self.setProperty("disclosure", True)

    def paintEvent(self, event):
        super().paintEvent(event)
        option = QStyleOptionButton()
        self.initStyleOption(option)
        option.rect = QRect(self.width() - 20, (self.height() - 10) // 2, 10, 10)
        painter = QPainter(self)
        self.style().drawPrimitive(QStyle.PE_IndicatorArrowDown, option, painter, self)


class ToggleSwitch(QCheckBox):
    """Draw a switch indicator while retaining Qt's checkbox interaction."""

    def __init__(self, text, parent=None):
        super().__init__(text, parent)
        self.setObjectName("preferenceSwitch")
        self._slide = QVariantAnimation(self)
        self._slide.setDuration(130)
        self._slide.setEasingCurve(QEasingCurve.Type.OutCubic)
        self._slide.valueChanged.connect(self.update)
        self.toggled.connect(self._animate)

    def _animate(self, checked):
        if not self.isVisible():
            self._slide.stop()
            return
        position = self._slide.currentValue() if self._slide.state() == self._slide.State.Running else float(not checked)
        self._slide.stop()
        self._slide.setStartValue(position)
        self._slide.setEndValue(float(checked))
        self._slide.start()

    def paintEvent(self, event):
        super().paintEvent(event)
        option = QStyleOptionButton()
        self.initStyleOption(option)
        rect = QRectF(self.style().subElementRect(QStyle.SubElement.SE_CheckBoxIndicator, option, self))
        if rect.width() < 30:
            return
        rect.adjust(1, 1, -1, -1)
        position = self._slide.currentValue() if self._slide.state() == self._slide.State.Running else float(self.isChecked())
        if self.layoutDirection() == Qt.LayoutDirection.RightToLeft:
            position = 1.0 - position
        enabled = self.isEnabled()
        colors = current_colors()
        track = colors["accent"] if self.isChecked() else colors["handle"]
        edge = colors["accent"] if self.hasFocus() or self.underMouse() else colors["handle"]
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        painter.setPen(QColor(edge if enabled else colors["border"]))
        painter.setBrush(QColor(track if enabled else colors["panel"]))
        painter.drawRoundedRect(rect, rect.height() / 2, rect.height() / 2)
        diameter = rect.height() - 5
        knob = QRectF(rect.left() + 2.5 + position * (rect.width() - rect.height()), rect.top() + 2.5,
                      diameter, diameter)
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(QColor(colors["switch_knob" if enabled else "disabled"]))
        painter.drawEllipse(knob)


class StepSpinBox(QDoubleSpinBox):
    """Paint clear step arrows over Qt's native spin box controls."""

    def paintEvent(self, event):
        super().paintEvent(event)
        if self.buttonSymbols() != self.ButtonSymbols.UpDownArrows:
            return

        option = QStyleOptionSpinBox()
        self.initStyleOption(option)
        colors = current_colors()
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        buttons = (
            (QStyle.SubControl.SC_SpinBoxUp, self.StepEnabledFlag.StepUpEnabled, -1),
            (QStyle.SubControl.SC_SpinBoxDown, self.StepEnabledFlag.StepDownEnabled, 1),
        )
        for control, step, direction in buttons:
            rect = self.style().subControlRect(QStyle.ComplexControl.CC_SpinBox, option, control, self)
            if rect.isEmpty():
                continue
            enabled = self.isEnabled() and bool(option.stepEnabled & step)
            active = enabled and bool(option.activeSubControls & control)
            surface = colors["active" if active else "button" if enabled else "panel"]
            painter.fillRect(rect, QColor(surface))
            painter.setPen(QColor(colors["border"]))
            painter.drawLine(rect.topLeft(), rect.bottomLeft())
            if direction < 0:
                painter.drawLine(rect.bottomLeft(), rect.bottomRight())

            x, y = QRectF(rect).center().toTuple()
            arrow = QPainterPath(QPointF(x - 4, y - 2 * direction))
            arrow.lineTo(x, y + 2 * direction)
            arrow.lineTo(x + 4, y - 2 * direction)
            color = colors["active_text" if active else "text" if enabled else "disabled"]
            painter.setPen(QPen(QColor(color), 1.6, Qt.SolidLine, Qt.RoundCap, Qt.RoundJoin))
            painter.drawPath(arrow)


class StereoPositionPad(QWidget):
    """Select a horizontal and vertical listening direction."""

    positionChanged = Signal(int, int)

    def __init__(self, parent=None):
        super().__init__(parent)
        self._position = (0, 0)
        self._dragging = False
        self._highlight = 0.0
        self._feedback = QVariantAnimation(self)
        self._feedback.setDuration(150)
        self._feedback.setEasingCurve(QEasingCurve.OutCubic)
        self._feedback.valueChanged.connect(self._set_highlight)
        self.setFixedSize(208, 208)
        self.setFocusPolicy(Qt.StrongFocus)
        self.setAccessibleName("声像方向控制板")
        self.setToolTip("拖动圆点或按方向键。横向调整左右，纵向模拟高度感。Home 键回到中心。")
        self.setCursor(Qt.OpenHandCursor)

    def position(self):
        return self._position

    def set_position(self, x, y):
        position = (min(100, max(-100, x)), min(100, max(-100, y)))
        if position != self._position:
            self._position = position
            self.update()
            self.positionChanged.emit(*position)

    def _grid(self):
        return QRectF(self.rect()).adjusted(23, 23, -23, -23)

    def _move_to(self, event):
        grid = self._grid()
        point = event.position() - grid.center()
        self.set_position(round(200 * point.x() / grid.width()), round(-200 * point.y() / grid.height()))

    def _set_highlight(self, value):
        self._highlight = value
        self.update()

    def _animate_feedback(self):
        level = 0.0
        if self.isEnabled():
            level = 1.0 if self._dragging else 0.55 if self.underMouse() or self.hasFocus() else 0.0
        self._feedback.stop()
        self._feedback.setStartValue(self._highlight)
        self._feedback.setEndValue(level)
        self._feedback.start()
        self.update()

    def event(self, event):
        handled = super().event(event)
        kind = event.type()
        if kind in (QEvent.EnabledChange, QEvent.UngrabMouse) and (not self.isEnabled() or kind == QEvent.UngrabMouse):
            self._dragging = False
            self.setCursor(Qt.OpenHandCursor)
        if kind in (QEvent.Enter, QEvent.Leave, QEvent.FocusIn, QEvent.FocusOut, QEvent.EnabledChange, QEvent.UngrabMouse):
            self._animate_feedback()
        return handled

    def mousePressEvent(self, event):
        if event.button() == Qt.LeftButton:
            self.setFocus(Qt.MouseFocusReason)
            self._dragging = True
            self.setCursor(Qt.ClosedHandCursor)
            self._animate_feedback()
            self._move_to(event)
            event.accept()
        else:
            super().mousePressEvent(event)

    def mouseMoveEvent(self, event):
        if event.buttons() & Qt.LeftButton:
            self._move_to(event)
            event.accept()
        else:
            super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event):
        if event.button() == Qt.LeftButton:
            self._move_to(event)
            self._dragging = False
            self.setCursor(Qt.OpenHandCursor)
            self._animate_feedback()
            event.accept()
        else:
            super().mouseReleaseEvent(event)

    def keyPressEvent(self, event):
        offsets = {Qt.Key_Left: (-5, 0), Qt.Key_Right: (5, 0), Qt.Key_Up: (0, 5), Qt.Key_Down: (0, -5)}
        key = event.key()
        if key == Qt.Key_Home:
            self.set_position(0, 0)
        elif key in offsets:
            x, y = self._position
            dx, dy = offsets[key]
            self.set_position(x + dx, y + dy)
        else:
            super().keyPressEvent(event)
            return
        event.accept()

    @staticmethod
    def _draw_glow(painter, center, radius, color):
        clear = QColor(color)
        clear.setAlpha(0)
        gradient = QRadialGradient(center, radius)
        gradient.setColorAt(0, color)
        gradient.setColorAt(1, clear)
        painter.setPen(Qt.NoPen)
        painter.setBrush(QBrush(gradient))
        painter.drawEllipse(center, radius, radius)

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.Antialiasing)
        enabled = self.isEnabled()
        highlight = self._highlight if enabled else 0
        frame = QRectF(self.rect()).adjusted(0.75, 0.75, -0.75, -0.75)
        edge = QLinearGradient(frame.topLeft(), frame.bottomRight())
        edge.setColorAt(0, QColor("#abf5ef" if self.hasFocus() and enabled else "#547890"))
        edge.setColorAt(0.52, QColor("#30455e"))
        edge.setColorAt(1, QColor("#6359a0" if enabled else "#34455d"))
        painter.setPen(QPen(QBrush(edge), 1.35))
        painter.setBrush(QColor("#101c2d"))
        painter.drawRoundedRect(frame, 23, 23)

        surface = frame.adjusted(4, 4, -4, -4)
        fill = QLinearGradient(surface.bottomLeft(), surface.topRight())
        fill.setColorAt(0.0, QColor("#1c294c" if enabled else "#182437"))
        fill.setColorAt(0.50, QColor("#18394f" if enabled else "#203249"))
        fill.setColorAt(1.0, QColor("#255975" if enabled else "#26394e"))
        mask = QPainterPath()
        mask.addRoundedRect(surface, 19, 19)
        painter.save()
        painter.setClipPath(mask)
        painter.fillRect(surface, fill)
        if enabled:
            self._draw_glow(painter, surface.topLeft() + QPointF(42, 28), 136,
                            QColor(79, 234, 207, 112 + round(24 * highlight)))
            self._draw_glow(painter, surface.bottomRight() - QPointF(24, 8), 140,
                            QColor(137, 108, 242, 130))
        painter.restore()

        grid = self._grid()
        center = grid.center()
        painter.setBrush(Qt.NoBrush)
        painter.setPen(QPen(QColor(219, 238, 255, 43 if enabled else 24), 1))
        painter.drawRoundedRect(grid, 9, 9)
        for fraction in (0.25, 0.75):
            x, y = grid.left() + fraction * grid.width(), grid.top() + fraction * grid.height()
            painter.drawLine(QPointF(x, grid.top()), QPointF(x, grid.bottom()))
            painter.drawLine(QPointF(grid.left(), y), QPointF(grid.right(), y))
        painter.setPen(QPen(QColor(220, 240, 255, 72 if enabled else 37), 1, Qt.DotLine))
        painter.drawLine(QPointF(center.x(), grid.top()), QPointF(center.x(), grid.bottom()))
        painter.drawLine(QPointF(grid.left(), center.y()), QPointF(grid.right(), center.y()))
        painter.setPen(QPen(QColor(225, 247, 255, 150 if enabled else 73), 1))
        painter.drawEllipse(center, 3, 3)

        label_font = painter.font()
        label_font.setPixelSize(11)
        label_font.setWeight(QFont.DemiBold)
        painter.setFont(label_font)
        painter.setPen(QColor("#e4f7ff" if enabled else "#9caec5"))
        for label, x, y in (
            ("上", center.x(), 14), ("下", center.x(), self.height() - 14),
            ("左", 14, center.y()), ("右", self.width() - 14, center.y()),
        ):
            painter.drawText(QRectF(x - 10, y - 9, 20, 18), Qt.AlignCenter, label)

        x, y = self._position
        point = QPointF(center.x() + grid.width() * x / 200, center.y() - grid.height() * y / 200)
        if enabled:
            painter.save()
            painter.setClipPath(mask)
            self._draw_glow(painter, point, 23 + 8 * highlight, QColor(116, 250, 228, 138 + round(45 * highlight)))
            painter.restore()
            painter.setPen(QPen(QColor(206, 255, 246, 111 + round(57 * highlight)), 1))
            painter.drawLine(QPointF(point.x(), grid.top()), QPointF(point.x(), grid.bottom()))
            painter.drawLine(QPointF(grid.left(), point.y()), QPointF(grid.right(), point.y()))
        radius = 8 + 2 * highlight
        painter.setPen(QPen(QColor("#e8fff9" if enabled else "#91a3b9"), 1.8))
        painter.setBrush(QColor("#143640" if enabled else "#27394e"))
        painter.drawEllipse(point, radius, radius)
        painter.setPen(Qt.NoPen)
        painter.setBrush(QColor("#baf9ea" if enabled else "#9cacc0"))
        painter.drawEllipse(point, 3 + highlight, 3 + highlight)


class ActionGrid(QWidget):
    """Fit action buttons into one row, wrapping to two when space is limited."""

    def __init__(self, buttons, parent=None):
        super().__init__(parent)
        self._buttons = tuple(buttons)
        self._columns = 0
        self._grid = QGridLayout(self)
        self._grid.setContentsMargins(0, 0, 0, 0)
        self._grid.setSpacing(7)
        self._arrange(2)

    def minimumSizeHint(self):
        width = 2 * max(button.minimumSizeHint().width() for button in self._buttons)
        return QSize(width + self._grid.spacing(), self._grid.minimumSize().height())

    def resizeEvent(self, event):
        count = len(self._buttons)
        required = count * max(button.sizeHint().width() for button in self._buttons)
        required += (count - 1) * self._grid.spacing()
        self._arrange(count if event.size().width() >= required else 2)
        super().resizeEvent(event)

    def _arrange(self, columns):
        if columns == self._columns:
            return
        for button in self._buttons:
            self._grid.removeWidget(button)
        for column in range(len(self._buttons)):
            self._grid.setColumnStretch(column, int(column < columns))
        for index, button in enumerate(self._buttons):
            row, column = divmod(index, columns)
            self._grid.addWidget(button, row, column)
        self._columns = columns


class ResponseOverview(QWidget):
    """Compact logarithmic preview of the target or current response."""

    def __init__(self, parent=None, *, expanded=False):
        super().__init__(parent)
        self.expanded = expanded
        self.setMinimumSize(185, 98)
        self.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Expanding)
        self.frequencies = np.geomspace(20, 20000, 600 if expanded else 160)
        self.target = None
        self.response = None
        self.prediction = None
        self.verification = None
        self.sweep_progress = None

    def set_curves(self, f, target=None, response=None, *, prediction=None, verification=None):
        self.target = None if target is None else np.interp(self.frequencies, f, target)
        self.response = None if response is None else np.interp(self.frequencies, f, response)
        self.prediction = None if prediction is None else np.interp(self.frequencies, f, prediction)
        self.verification = None if verification is None else np.interp(self.frequencies, f, verification)
        self.update()

    def set_sweep_progress(self, value):
        self.sweep_progress = value
        self.update()

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        colors = current_colors()
        card = QRectF(self.rect()).adjusted(0.5, 0.5, -0.5, -0.5)
        if not self.expanded:
            painter.setPen(QColor(colors["border"]))
            painter.setBrush(QColor(colors["bg"]))
            painter.drawRoundedRect(card, 8, 8)

        curves = [curve for curve in (self.target, self.response, self.prediction, self.verification) if curve is not None]
        low = min([-4] + [float(np.min(curve)) for curve in curves])
        high = max([6] + [float(np.max(curve)) for curve in curves])
        step = 5 * max(1, int(np.ceil((high - low) / 25)))
        low = int(np.floor(low / step)) * step
        high = int(np.ceil(high / step)) * step

        plot = card.adjusted(67 if self.expanded else 42, 13, -26, -28 if self.expanded else -21)
        font = QFont("Segoe UI")
        font.setPixelSize(14 if self.expanded else 11)
        painter.setFont(font)
        for value in range(low, high + step, step):
            y = plot.bottom() - (value - low) * plot.height() / (high - low)
            painter.setPen(QColor(colors["zero" if value == 0 else "grid"]))
            painter.drawLine(QPointF(plot.left(), y), QPointF(plot.right(), y))
            painter.setPen(QColor(colors["fg"]))
            label = f"{value:+d}" if value else "0"
            if self.expanded or value == high:
                label += " dB"
            painter.drawText(QRectF(card.left() + 1, y - 10, plot.left() - card.left() - 10, 20),
                             Qt.AlignRight | Qt.AlignVCenter, label)

        ticks = [(20, "20 Hz"), (100, "100"), (1000, "1k"), (20000, "20 kHz")]
        if self.expanded and plot.width() > 570:
            ticks = [(20, "20 Hz"), (50, "50"), (100, "100"), (200, "200"), (500, "500"),
                     (1000, "1k"), (2000, "2k"), (5000, "5k"), (10000, "10k"), (20000, "20 kHz")]
        elif plot.width() > 300:
            ticks.insert(3, (5000, "5k"))
        for freq, label in ticks:
            x = plot.left() + np.log10(freq / 20) / 3 * plot.width()
            painter.setPen(QColor(colors["grid"]))
            painter.drawLine(QPointF(x, plot.top()), QPointF(x, plot.bottom()))
            painter.setPen(QColor(colors["fg"]))
            painter.drawText(QRectF(x - 28, plot.bottom() + 3, 56, 18), Qt.AlignCenter, label)

        if self.sweep_progress is not None:
            x = plot.left() + self.sweep_progress * plot.width()
            beam = QRectF(x - 22, plot.top(), 44, plot.height())
            highlight = QLinearGradient(beam.topLeft(), beam.topRight())
            tint = QColor(colors["accent"])
            tint.setAlpha(0)
            highlight.setColorAt(0, tint)
            highlight.setColorAt(1, tint)
            tint.setAlpha(55)
            highlight.setColorAt(0.5, tint)
            painter.fillRect(beam.intersected(plot), highlight)
            painter.setPen(QPen(QColor(colors["accent"]), 1.2))
            painter.drawLine(QPointF(x, plot.top()), QPointF(x, plot.bottom()))

        painter.save()
        painter.setClipRect(plot.adjusted(-3, -5, 3, 2))

        def curve_path(curve):
            path = QPainterPath()
            for i, value in enumerate(curve):
                x = plot.left() + i * plot.width() / (len(curve) - 1)
                y = plot.bottom() - (value - low) * plot.height() / (high - low)
                if i == 0:
                    path.moveTo(x, y)
                else:
                    path.lineTo(x, y)
            return path

        if curves:
            color = colors["smooth"] if self.response is not None else colors["target"]
            line = curve_path(self.response if self.response is not None else self.target)
            if not self.expanded:
                area = QPainterPath(line)
                area.lineTo(plot.bottomRight())
                area.lineTo(plot.bottomLeft())
                area.closeSubpath()
                gradient = QLinearGradient(plot.topLeft(), plot.bottomLeft())
                tint = QColor(color)
                tint.setAlpha(50)
                gradient.setColorAt(0, tint)
                tint.setAlpha(0)
                gradient.setColorAt(1, tint)
                painter.fillPath(area, gradient)
            painter.setBrush(Qt.BrushStyle.NoBrush)
            painter.setPen(QPen(QColor(color), 2.4))
            painter.drawPath(line)
            if self.target is not None and self.response is not None:
                painter.setPen(QPen(QColor(colors["target"]), 1.6, Qt.PenStyle.DashLine))
                painter.drawPath(curve_path(self.target))
            for curve, color, line_style in ((self.prediction, "corr", Qt.DashLine),
                                             (self.verification, "verify", Qt.SolidLine)):
                if curve is not None:
                    painter.setPen(QPen(QColor(colors[color]), 1.8, line_style))
                    painter.drawPath(curve_path(curve))
        painter.restore()


class AuditionWaveform(QWidget):
    """Show a peak overview of the loaded audio and the playback position."""

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setMinimumHeight(104)
        self.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Expanding)
        self.setAccessibleName("试听音频波形")
        self.peaks = np.empty(0)
        self.position = 0.0

    def set_audio(self, samples):
        if samples is None or not len(samples):
            self.peaks = np.empty(0)
        else:
            starts = np.linspace(0, len(samples), min(len(samples), 180) + 1, dtype=int)[:-1]
            upper = np.maximum.reduceat(samples, starts, axis=0)
            lower = np.minimum.reduceat(samples, starts, axis=0)
            peaks = np.maximum(upper, -lower)
            if peaks.ndim == 2:
                peaks = peaks.max(axis=1)
            peaks = np.nan_to_num(peaks, nan=0.0, posinf=0.0, neginf=0.0)
            self.peaks = peaks / max(1e-9, float(peaks.max()))
        self.update()

    def set_position(self, value):
        self.position = value / 1000.0
        self.update()

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        colors = current_colors()
        panel = QRectF(self.rect()).adjusted(0.5, 0.5, -0.5, -0.5)
        painter.setPen(QColor(colors["border"]))
        painter.setBrush(QColor(colors["bg"]))
        painter.drawRoundedRect(panel, 13, 13)
        plot = panel.adjusted(13, 11, -13, -11)
        middle = plot.center().y()
        painter.setPen(QColor(colors["grid"]))
        for i in range(9):
            x = plot.left() + i * plot.width() / 8
            painter.drawLine(QPointF(x, plot.top()), QPointF(x, plot.bottom()))
        if not len(self.peaks):
            painter.setPen(QColor(colors["fg"]))
            painter.drawText(plot, Qt.AlignmentFlag.AlignCenter, "打开音频文件或载入测试信号")
            return
        cursor = plot.left() + self.position * plot.width()
        read = QPen(QColor(colors["smooth"]), 2)
        unread = QPen(QColor(colors["raw"]), 2)
        for index, peak in enumerate(self.peaks):
            x = plot.left() + (index + 0.5) * plot.width() / len(self.peaks)
            height = max(0.5, 0.46 * peak * plot.height())
            painter.setPen(read if x <= cursor else unread)
            painter.drawLine(QPointF(x, middle - height), QPointF(x, middle + height))
        painter.setPen(QPen(QColor(colors["accent"]), 1.2))
        painter.drawLine(QPointF(cursor, plot.top()), QPointF(cursor, plot.bottom()))


class FrequencyAxis(pg.AxisItem):
    """以常用音频频点显示对数轴，避免小数和科学计数法挤在一起。"""

    def logTickValues(self, minVal, maxVal, size, stdTicks):
        frequencies = (20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000)
        ticks = [float(np.log10(f)) for f in frequencies if minVal <= np.log10(f) <= maxVal]
        if size < 500:
            ticks = [t for t in ticks if round(10 ** t) not in (50, 500, 5000)]
        if len(ticks) < 3:
            low, high = 10 ** minVal, 10 ** maxVal
            gap = (high - low) / max(3, int(size) // 75)
            if gap > 0:
                magnitude = 10 ** np.floor(np.log10(gap))
                step = next(factor * magnitude for factor in (1, 2, 5, 10) if factor * magnitude >= gap)
                ticks = np.log10(np.arange(np.ceil(low / step), np.floor(high / step) + 1) * step).tolist()
        return [(1, ticks)]

    def logTickStrings(self, values, scale, spacing):
        return [f"{10 ** v / 1000:.5g}k" if 10 ** v >= 999 else f"{10 ** v:.5g}" for v in values]


class FrequencyPlot(pg.PlotWidget):
    """Log-frequency plot with reusable cursor and editable axis limits."""

    def __init__(self, quantity, unit, initial_y, parent=None):
        super().__init__(parent, axisItems={"bottom": FrequencyAxis(orientation="bottom")})
        self.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Expanding)
        self.setMinimumHeight(135)
        self.plotItem.setMenuEnabled(False)
        self.getAxis("bottom").enableAutoSIPrefix(False)
        self.getAxis("left").enableAutoSIPrefix(False)
        self.getAxis("left").setWidth(62)
        self.setLogMode(x=True, y=False)
        self.setLabel("bottom", "频率", units="Hz")
        self.setLabel("left", quantity, units=unit)
        self.showGrid(x=True, y=True, alpha=0.22)
        self._unit = unit
        self._default_y = initial_y
        self._auto_scale_y = True
        self._cursor_traces = ()
        self._set_default_ranges()
        self.getViewBox().setLimits(xMin=np.log10(1), xMax=np.log10(100000), minXRange=0.001,
                                    yMin=-300, yMax=300, minYRange=0.1)
        self.getViewBox().sigRangeChangedManually.connect(self._manual_range_changed)
        pen = pg.mkPen("#a0d6e5", width=1, style=Qt.DashLine)
        self.cursor_x = pg.InfiniteLine(angle=90, pen=pen)
        self.cursor_y = pg.InfiniteLine(angle=0, pen=pen)
        for line in (self.cursor_x, self.cursor_y):
            line.setZValue(10)
            line.hide()
            self.addItem(line, ignoreBounds=True)
        self.cursor_readout = QLabel(self.viewport())
        self.cursor_readout.setAttribute(Qt.WA_TransparentForMouseEvents)
        self.cursor_readout.hide()
        self.viewport().setMouseTracking(True)
        self.setContextMenuPolicy(Qt.CustomContextMenu)
        self.customContextMenuRequested.connect(self._axis_menu)

    def apply_theme(self, colors):
        apply_plot_theme(self, colors)
        for line in (self.cursor_x, self.cursor_y):
            line.setPen(colors["cursor"], width=1, style=Qt.DashLine)
        self.cursor_readout.setStyleSheet(
            f"color:{colors['text']}; background:{colors['panel']}; border:1px solid {colors['border']};"
            "border-radius:7px; padding:4px 7px;"
        )
        for curve, token in self._theme_curves:
            recolor_curve(curve, colors[token])

    def _move_cursor(self, position):
        view = self.getViewBox()
        if not view.sceneBoundingRect().contains(position):
            self._hide_cursor()
            return
        point = view.mapSceneToView(position)
        frequency = 10 ** point.x()
        if frequency < 1000:
            frequency_text = f"{frequency:.1f} Hz"
        else:
            frequency_text = f"{frequency / 1000:.3f} kHz"
        readout = []
        for name, curve in self._cursor_traces:
            if not curve.isVisible():
                continue
            x, y = curve.getData()
            if x is not None and len(x) and x[0] <= point.x() <= x[-1]:
                value = np.interp(point.x(), x, y)
                if np.isfinite(value):
                    readout.append(f"{name}  {value:+.1f} {self._unit}")
        pairs = ["   ·   ".join(readout[i:i + 2]) for i in range(0, len(readout), 2)]
        self.cursor_readout.setText("\n".join([f"{frequency_text}   |   {point.y():+.1f} {self._unit}", *pairs]))
        self.cursor_readout.adjustSize()
        corner = self.mapFromScene(view.sceneBoundingRect().topLeft())
        # Place the readout away from the pointer so it never covers the intersection.
        top = corner.y() + 6
        if self.mapFromScene(position).y() < top + self.cursor_readout.height() + 6:
            top = self.mapFromScene(view.sceneBoundingRect().bottomLeft()).y() - self.cursor_readout.height() - 6
        self.cursor_readout.move(corner.x() + 8, max(corner.y(), top))
        self.cursor_readout.show()
        self.cursor_x.setPos(point.x())
        self.cursor_y.setPos(point.y())
        self.cursor_x.show()
        self.cursor_y.show()

    def _hide_cursor(self):
        self.cursor_readout.hide()
        self.cursor_x.hide()
        self.cursor_y.hide()

    def mouseMoveEvent(self, event):
        super().mouseMoveEvent(event)
        self._move_cursor(self.mapToScene(event.position().toPoint()))

    def leaveEvent(self, event):
        self._hide_cursor()
        super().leaveEvent(event)

    def _manual_range_changed(self, axes):
        if axes[1]:
            self._auto_scale_y = False

    def _set_default_ranges(self):
        self._auto_scale_y = True
        self.setXRange(np.log10(20), np.log10(20000), padding=0)
        self.setYRange(*self._default_y, padding=0)

    def set_axis_ranges(self, low_hz, high_hz, low_db, high_db):
        if (not 1 <= low_hz < high_hz <= 100000 or np.log10(high_hz / low_hz) < 0.001
                or not -300 <= low_db < high_db <= 300 or round(high_db - low_db, 8) < 0.1):
            raise ValueError("最小值必须小于最大值。频率范围至少相差 0.23%，电平范围至少相差 0.1 dB。")
        self._auto_scale_y = False
        self.setXRange(np.log10(low_hz), np.log10(high_hz), padding=0)
        self.setYRange(low_db, high_db, padding=0)

    def _axis_menu(self, position):
        self._hide_cursor()
        menu = QMenu(self)
        limits = menu.addAction("设置坐标范围…")
        reset = menu.addAction("恢复默认坐标范围")
        legend = self.getPlotItem().legend
        if legend is not None and legend.items:
            menu.addSeparator()
            show_legend = menu.addAction("显示图例")
            show_legend.setCheckable(True)
            show_legend.setChecked(legend.isVisible())
            show_legend.toggled.connect(legend.setVisible)
        choice = menu.exec(self.viewport().mapToGlobal(position))
        if choice is limits:
            self._edit_axis_ranges()
        elif choice is reset:
            self._set_default_ranges()
        menu.deleteLater()

    def _edit_axis_ranges(self):
        dialog = QDialog(self)
        dialog.setWindowTitle("设置坐标范围")
        layout = QFormLayout(dialog)
        (x_min, x_max), (y_min, y_max) = self.viewRange()
        fields = []
        for label, bounds, value, suffix in (
            ("起始频率", (1, 100000), 10 ** x_min, " Hz"),
            ("结束频率", (1, 100000), 10 ** x_max, " Hz"),
            ("最低电平", (-300, 300), y_min, f" {self._unit}"),
            ("最高电平", (-300, 300), y_max, f" {self._unit}"),
        ):
            field = StepSpinBox()
            field.setDecimals(2)
            field.setRange(*bounds)
            field.setValue(value)
            field.setSuffix(suffix)
            layout.addRow(label, field)
            fields.append(field)
        error = QLabel()
        error.setWordWrap(True)
        layout.addRow(error)
        buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        buttons.button(QDialogButtonBox.Ok).setText("应用范围")
        buttons.button(QDialogButtonBox.Cancel).setText("取消")
        layout.addRow(buttons)

        def accept():
            try:
                self.set_axis_ranges(*(field.value() for field in fields))
            except ValueError as issue:
                error.setText(str(issue))
                return
            dialog.accept()

        buttons.accepted.connect(accept)
        buttons.rejected.connect(dialog.reject)
        dialog.exec()
        dialog.deleteLater()


class ResponsePlot(FrequencyPlot):
    """幅频响应：原始 / 平滑 / 目标曲线。"""

    def __init__(self, parent=None):
        super().__init__("相对电平", "dB", (-32, 17), parent)
        self.addLegend(offset=(-12, -12), labelTextColor="#ebe7f7", colCount=2,
                       brush=pg.mkBrush(29, 30, 43, 242), pen=pg.mkPen("#4b4c61"))
        self.raw = self.plot(name="实测（原始）", pen=pg.mkPen(COLORS["raw"], width=1))
        self.smooth = self.plot(name="实测（平滑）", pen=pg.mkPen(COLORS["smooth"], width=2.2))
        self.target = self.plot(
            name="目标曲线", pen=pg.mkPen(COLORS["target"], width=1.8, style=Qt.DashLine)
        )
        self.ref = self.plot(
            name="保留的实测参考", pen=pg.mkPen(COLORS["ref"], width=1.6, style=Qt.DashLine)
        )
        self.ref.setData([], [])
        self.verify = self.plot(
            name="校正后实测（验证）", pen=pg.mkPen(COLORS["verify"], width=2.0)
        )
        self.verify.setData([], [])
        self.prediction = self.plot(name="校正后预估（形状）", pen=pg.mkPen(COLORS["corr"], width=1.8, style=Qt.DashLine))
        self.prediction.setData([], [])
        self.plotItem.legend.removeItem(self.prediction)
        self.plotItem.legend.removeItem(self.ref)
        self.plotItem.legend.removeItem(self.verify)
        self.channel_curves = [
            self.plot(pen=pg.mkPen(color, width=1.15))
            for color in ("#be94f2", "#f4a76b")
        ]
        self.position_curves = [
            self.plot(pen=pg.mkPen(color, width=1, style=Qt.DotLine))
            for color in ("#a5cbe6", "#6ba4b7", "#7cbf9b", "#98a5c7", "#87b3b2")
        ]
        self._cursor_traces = (
            ("实测", self.smooth), ("目标", self.target), ("预估", self.prediction),
            ("验证", self.verify), ("参考", self.ref),
            ("左声道", self.channel_curves[0]), ("右声道", self.channel_curves[1]),
        ) + tuple(
            (name, curve) for name, curve in zip(
                ("主听位", "左侧测点", "右侧测点", "左侧外测点", "右侧外测点"), self.position_curves
            )
        )
        self._theme_curves = (
            (self.raw, "raw"), (self.smooth, "smooth"), (self.target, "target"), (self.ref, "ref"),
            (self.verify, "verify"), (self.prediction, "corr"), *zip(self.channel_curves, ("left", "right")),
        )
        self.apply_theme(current_colors())

    def apply_theme(self, colors):
        super().apply_theme(colors)
        for curve, color in zip(self.position_curves, colors["positions"], strict=True):
            recolor_curve(curve, color)

    def set_positions(self, positions, *, excluded=None):
        for index, curve in enumerate(self.position_curves):
            if index < len(positions) and index != excluded:
                f, db = _downsample(*positions[index])
                curve.setData(f, db)
            else:
                curve.setData([], [])

    def set_channels(self, f, channels):
        legend = self.plotItem.legend
        for index, curve in enumerate(self.channel_curves):
            if channels is None:
                curve.setData([], [])
                legend.removeItem(curve)
                continue
            if legend.getLabel(curve) is None:
                legend.addItem(curve, ("左声道", "右声道")[index])
            freqs, db = _downsample(f, channels[index])
            curve.setData(freqs, db)

    def set_data(self, f, raw_db, smooth_db, target_db):
        legend = self.plotItem.legend
        for curve, values in ((self.raw, raw_db), (self.smooth, smooth_db)):
            curve.setData(*_downsample(f, values))
            if not len(values):
                legend.removeItem(curve)
            elif legend.getLabel(curve) is None:
                legend.addItem(curve, curve.name())
        self.set_target(f, target_db)

    def set_target(self, f, db):
        f, db = _downsample(f, db)
        self.target.setData(f, db)

    def set_prediction(self, f, db):
        if f is None or db is None:
            self.prediction.setData([], [])
            self.plotItem.legend.removeItem(self.prediction)
            return
        if self.plotItem.legend.getLabel(self.prediction) is None:
            self.plotItem.legend.addItem(self.prediction, "校正后预估（形状）")
        f, db = _downsample(f, db)
        self.prediction.setData(f, db)

    def set_ref(self, f, db):
        if f is None or db is None or len(db) == 0:
            self.ref.setData([], [])
            self.plotItem.legend.removeItem(self.ref)
            return
        if self.plotItem.legend.getLabel(self.ref) is None:
            self.plotItem.legend.addItem(self.ref, "保留的实测参考")
        f, d = _downsample(f, db)
        self.ref.setData(f, d)

    def set_verify(self, f, db, label="复测"):
        if f is None or db is None or len(db) == 0:
            self.verify.setData([], [])
            self.plotItem.legend.removeItem(self.verify)
            return
        legend = self.plotItem.legend
        current = legend.getLabel(self.verify)
        if current is None:
            legend.addItem(self.verify, label)
        elif current.text != label:
            current.setText(label)
        f, d = _downsample(f, db)
        self.verify.setData(f, d)


class CorrectionPlot(FrequencyPlot):
    """校正曲线（EQ 需要施加的增益）。"""

    def __init__(self, parent=None):
        super().__init__("校正量", "dB", (-4, 2), parent)
        self.zero = pg.InfiniteLine(pos=0, angle=0, pen=pg.mkPen("#596170", style=Qt.DashLine))
        self.addItem(self.zero)
        self.curve = self.plot(pen=pg.mkPen(COLORS["corr"], width=2.2))
        self.addLegend(offset=(-12, -12), labelTextColor="#d5e7f7")
        self.plotItem.legend.setOpacity(0)
        self.channel_curves = [self.plot(pen=pg.mkPen(color, width=1.8)) for color in ("#be94f2", "#f4a76b")]
        self._cursor_traces = (("EQ 增益", self.curve), ("左", self.channel_curves[0]), ("右", self.channel_curves[1]))
        self._theme_curves = ((self.curve, "corr"), *zip(self.channel_curves, ("left", "right")))
        self.apply_theme(current_colors())

    def apply_theme(self, colors):
        super().apply_theme(colors)
        self.zero.setPen(colors["zero"], style=Qt.DashLine)

    def set_data(self, f, corr_db, channels=()):
        legend = self.plotItem.legend
        legend.setOpacity(1 if channels else 0)
        if channels:
            self.curve.setData([], [])
            for index, (curve, db) in enumerate(zip(self.channel_curves, channels, strict=True)):
                curve.setData(*_downsample(f, db))
                if legend.getLabel(curve) is None:
                    legend.addItem(curve, ("左声道 EQ", "右声道 EQ")[index])
        else:
            self.curve.setData(*_downsample(f, corr_db))
            for curve in self.channel_curves:
                curve.setData([], [])
                legend.removeItem(curve)
        visible = np.asarray(channels if channels else corr_db)
        self._default_y = (min(-4, float(visible.min()) - 1), max(2, float(visible.max()) + 1)) if visible.size else (-4, 2)
        if self._auto_scale_y:
            self.setYRange(*self._default_y, padding=0)


class RtaPlot(FrequencyPlot):
    """实时频谱（RTA）。"""

    def __init__(self, parent=None):
        super().__init__("电平", "dBFS", (-100, 0), parent)
        self.curve = self.plot(pen=pg.mkPen(COLORS["rta"], width=1.8))
        self.peak = self.plot(pen=pg.mkPen(COLORS["peak"], width=1, style=Qt.DashLine))
        self._cursor_traces = (("频谱", self.curve), ("峰值", self.peak))
        self._theme_curves = ((self.curve, "rta"), (self.peak, "peak"))
        self.apply_theme(current_colors())

    def set_data(self, f, db, peak_db=None):
        self.curve.setData(f, db)
        bottom = float(np.min(db)) - 3 if len(db) else -100
        self.curve.setFillLevel(bottom)
        if peak_db is not None:
            self.peak.setData(f, peak_db)
        else:
            self.peak.setData([], [])
