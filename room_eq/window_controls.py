"""Theme-aware controls for the Windows workspace header."""

from PySide6.QtCore import QPointF, QRectF, QSize, Qt
from PySide6.QtGui import QColor, QPainter, QPen
from PySide6.QtWidgets import QAbstractButton, QHBoxLayout, QWidget

from .theme import current_colors


class CaptionButton(QAbstractButton):
    def __init__(self, action, label, parent):
        super().__init__(parent)
        self.action = action
        self.setObjectName(f"caption-{action}")
        self.setText(label)
        self.setToolTip(label)
        self.setAccessibleName(label)
        self.setFocusPolicy(Qt.StrongFocus)
        self.setCursor(Qt.PointingHandCursor)
        self.setAttribute(Qt.WA_Hover)
        self.setFixedSize(QSize(30, 36))

    def paintEvent(self, event):
        colors = current_colors()
        fill, edge = map(QColor, colors["caption_buttons"][self.action])
        painter = QPainter(self)
        painter.setRenderHint(QPainter.Antialiasing)
        painter.translate(self.width() / 2, self.height() / 2)
        center = QPointF()

        if self.underMouse() or self.isDown():
            hover = QColor(fill)
            hover.setAlpha(50 if self.isDown() else 30)
            painter.setPen(Qt.NoPen)
            painter.setBrush(hover)
            painter.drawEllipse(center, 13, 13)
        if self.hasFocus():
            painter.setPen(QPen(QColor(colors["accent"]), 1.5))
            painter.setBrush(Qt.NoBrush)
            painter.drawEllipse(center, 12, 12)

        painter.setBrush(fill.darker(117) if self.isDown() else fill)
        painter.setPen(QPen(edge, 1))
        painter.drawEllipse(center, 8, 8)
        painter.setBrush(Qt.NoBrush)
        painter.setPen(QPen(QColor("#18212d"), 1.2, Qt.SolidLine, Qt.RoundCap, Qt.RoundJoin))
        if self.action == "minimize":
            painter.drawLine(QPointF(-3, 0), QPointF(3, 0))
        elif self.action == "close":
            painter.drawLine(QPointF(-2.5, -2.5), QPointF(2.5, 2.5))
            painter.drawLine(QPointF(-2.5, 2.5), QPointF(2.5, -2.5))
        elif self.isChecked():
            painter.drawPolyline([QPointF(-1, -3.5), QPointF(3.5, -3.5), QPointF(3.5, 1)])
            painter.drawRoundedRect(QRectF(-3.5, -1, 4.5, 4.5), 0.7, 0.7)
        else:
            painter.drawRoundedRect(QRectF(-3, -3, 6, 6), 0.7, 0.7)


class WindowControls(QWidget):
    def __init__(self, window):
        super().__init__()
        self.setObjectName("windowControls")
        self._window = window
        layout = QHBoxLayout(self)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.setSpacing(2)
        minimize = CaptionButton("minimize", "最小化", self)
        self.maximize = CaptionButton("maximize", "最大化", self)
        close = CaptionButton("close", "关闭", self)
        minimize.clicked.connect(window.showMinimized)
        self.maximize.clicked.connect(self._toggle_maximized)
        close.clicked.connect(window.close)
        for button in (minimize, self.maximize, close):
            layout.addWidget(button)

        self.maximize.setCheckable(True)
        window.windowHandle().windowStateChanged.connect(self._update_maximized)
        self._update_maximized(window.windowState())

    def _toggle_maximized(self):
        if self._window.isMaximized():
            self._window.showNormal()
        else:
            self._window.showMaximized()

    def _update_maximized(self, state):
        maximized = bool(state & Qt.WindowMaximized)
        label = "还原窗口" if maximized else "最大化"
        self.maximize.setChecked(maximized)
        self.maximize.setText(label)
        self.maximize.setAccessibleName(label)
        self.maximize.setToolTip(label)
