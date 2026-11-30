"""Native startup animation drawn with Qt."""

import ctypes
import sys
from math import exp, log10, sin, tau

from PySide6.QtCore import QPointF, QRectF, Qt, QVariantAnimation, Signal
from PySide6.QtGui import (
    QColor,
    QCursor,
    QFont,
    QLinearGradient,
    QPainter,
    QPainterPath,
    QPen,
    QRadialGradient,
)
from PySide6.QtWidgets import QApplication, QWidget

from . import APP_NAME


def startup_animation_enabled(app):
    if app.platformName() in {"offscreen", "minimal"}:
        return False
    if sys.platform == "win32":
        enabled = ctypes.c_int(1)
        # SPI_GETCLIENTAREAANIMATION queries Windows' Animation effects setting.
        ctypes.windll.user32.SystemParametersInfoW(0x1042, 0, ctypes.byref(enabled), 0)
        return bool(enabled.value)
    return True


class StartupSplash(QWidget):
    finished = Signal()

    def __init__(self, icon, parent=None):
        super().__init__(parent, Qt.WindowType.SplashScreen | Qt.WindowType.FramelessWindowHint)
        self.setWindowTitle(f"{APP_NAME} 正在启动")
        self.setAccessibleName(f"{APP_NAME} 正在启动。按 Esc 跳过动画。")
        self.setAttribute(Qt.WidgetAttribute.WA_TranslucentBackground)
        self.setFocusPolicy(Qt.FocusPolicy.StrongFocus)
        self.setFixedSize(648, 342)
        screen = QApplication.screenAt(QCursor.pos()) or QApplication.primaryScreen()
        if screen is not None:
            self.move(screen.availableGeometry().center() - self.rect().center())
        self.logo = icon.pixmap(44, 44)
        self.progress = 0.0
        self.animation = QVariantAnimation(self)
        self.animation.setStartValue(0.0)
        self.animation.setEndValue(1.0)
        self.animation.setDuration(1050)
        self.animation.valueChanged.connect(self._set_progress)
        self.animation.finished.connect(self.finished)

    def play(self):
        self.animation.start()

    def _set_progress(self, progress):
        self.progress = progress
        self.update()

    def keyPressEvent(self, event):
        if event.key() == Qt.Key.Key_Escape:
            self.animation.stop()
            self.finished.emit()
            event.accept()
        else:
            super().keyPressEvent(event)

    def paintEvent(self, event):
        painter = QPainter(self)
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        surface = QRectF(self.rect()).adjusted(0.75, 0.75, -0.75, -0.75)
        background = QLinearGradient(surface.topLeft(), surface.bottomRight())
        background.setColorAt(0, QColor("#17283b"))
        background.setColorAt(1, QColor("#0d1422"))
        painter.setBrush(background)
        painter.setPen(QPen(QColor("#375164"), 1.5))
        painter.drawRoundedRect(surface, 20, 20)

        painter.drawPixmap(32, 27, self.logo)
        title = QFont("Segoe UI")
        title.setPixelSize(34)
        title.setWeight(QFont.Weight.Bold)
        painter.setFont(title)
        painter.setPen(QColor("#edf7ff"))
        painter.drawText(QPointF(91, 51), APP_NAME)
        small = QFont(self.font())
        small.setPixelSize(13)
        painter.setFont(small)
        painter.setPen(QColor("#a7becf"))
        painter.drawText(QPointF(93, 74), "房间声学校正")

        plot = QRectF(33, 96, 582, 192)
        self._paint_sweep(painter, plot)

        painter.setFont(small)
        painter.setPen(QColor("#a7becf"))
        painter.drawText(QPointF(50, 313), "正在启动…")
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(QColor("#6ce6d3"))
        painter.drawEllipse(QPointF(36, 308), 3.0, 3.0)
        painter.setPen(QColor("#8fa8bc"))
        painter.drawText(QRectF(505, 298, 109, 20), Qt.AlignmentFlag.AlignRight, "Esc 跳过")

    def _paint_sweep(self, painter, plot):
        panel = QPainterPath()
        panel.addRoundedRect(plot, 12, 12)
        painter.setPen(QPen(QColor("#284052"), 1))
        painter.setBrush(QColor("#0a1523"))
        painter.drawPath(panel)
        painter.setBrush(Qt.BrushStyle.NoBrush)

        painter.save()
        painter.setClipPath(panel)
        left, top, width = plot.left(), plot.top(), plot.width()
        sweep = min(1.0, 0.10 + 1.05 * self.progress)
        x_head = left + sweep * width
        glow = QRadialGradient(QPointF(x_head, top + 80), 202)
        glow.setColorAt(0, QColor(18, 132, 151, 65))
        glow.setColorAt(1, QColor(18, 132, 151, 0))
        painter.fillRect(plot, glow)

        painter.setPen(QPen(QColor("#1c3246"), 1))
        for column in range(1, 14):
            x = left + column * width / 14
            painter.drawLine(QPointF(x, top), QPointF(x, plot.bottom() - 25))
        for offset in (28, 56, 84, 112, 140, 167):
            painter.drawLine(QPointF(left, top + offset), QPointF(plot.right(), top + offset))

        target_pen = QPen(QColor("#baa47a"), 1.2, Qt.PenStyle.DashLine)
        painter.setPen(target_pen)
        painter.drawLine(QPointF(left, top + 43), QPointF(plot.right(), top + 119))

        response = QPainterPath()
        waveform = QPainterPath()
        head = QPointF()
        for index in range(241):
            u = index / 240
            x = left + u * width
            ripple = 10 * sin(tau * (3.1 * u + 1.9 * u * u)) + 3 * sin(tau * 11 * u)
            resonance = 19 * exp(-((u - 0.16) / 0.060) ** 2)
            y = top + 54 + u * 64 - resonance - ripple * (1 - u * 0.72)
            phase = tau * (0.38 * (exp(4 * u) - 1) - self.progress * 1.8)
            wave_y = top + 145 + sin(phase) * (7 + 6 * sin(tau * 0.47 * u))
            if index == 0:
                response.moveTo(x, y)
                waveform.moveTo(x, wave_y)
            else:
                response.lineTo(x, y)
                waveform.lineTo(x, wave_y)
            if u <= sweep:
                head = QPointF(x, y)

        painter.setPen(QPen(QColor("#2c5263"), 1.35))
        painter.drawPath(response)
        painter.setPen(QPen(QColor("#253e59"), 1.0))
        painter.drawPath(waveform)

        painter.save()
        painter.setClipRect(QRectF(left, top, sweep * width, plot.height()), Qt.ClipOperation.IntersectClip)
        trail = QLinearGradient(QPointF(left, top), QPointF(max(left + 1, x_head), top))
        trail.setColorAt(0, QColor("#378fba"))
        trail.setColorAt(1, QColor("#85f8df"))
        painter.setPen(QPen(QColor(34, 203, 192, 34), 9.0))
        painter.drawPath(response)
        painter.setPen(QPen(trail, 2.3))
        painter.drawPath(response)
        painter.setPen(QPen(QColor("#4b8abe"), 1.15))
        painter.drawPath(waveform)
        painter.restore()

        if sweep < 1.0:
            beam = QLinearGradient(QPointF(x_head, top), QPointF(x_head, top + 167))
            beam.setColorAt(0, QColor(129, 248, 224, 0))
            beam.setColorAt(0.46, QColor("#81f8e0"))
            beam.setColorAt(1, QColor(129, 248, 224, 0))
            painter.setPen(QPen(beam, 1.1))
            painter.drawLine(QPointF(x_head, top), QPointF(x_head, top + 167))
            bloom = QRadialGradient(head, 12)
            bloom.setColorAt(0, QColor("#cbfff3"))
            bloom.setColorAt(0.30, QColor(111, 249, 223, 165))
            bloom.setColorAt(1, QColor(111, 249, 223, 0))
            painter.setPen(Qt.PenStyle.NoPen)
            painter.setBrush(bloom)
            painter.drawEllipse(head, 12, 12)
            painter.setBrush(QColor("#d9fff7"))
            painter.drawEllipse(head, 2.7, 2.7)
        painter.restore()

        ticks = QFont("Segoe UI")
        ticks.setPixelSize(11)
        painter.setFont(ticks)
        painter.setPen(QColor("#8fa8bc"))
        for frequency, label in ((20, "20 Hz"), (100, "100 Hz"), (1000, "1 kHz"),
                                 (10000, "10 kHz"), (20000, "20 kHz")):
            position = log10(frequency / 20) / 3
            x = left + 30 + position * (width - 60)
            box = QRectF(x - 28, plot.bottom() - 22, 56, 17)
            painter.drawText(box, Qt.AlignmentFlag.AlignCenter, label)
