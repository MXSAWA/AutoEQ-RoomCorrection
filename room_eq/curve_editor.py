"""Non-destructive graphical editor. All pointer changes stay local until accepted."""
from dataclasses import replace
from math import log10

import numpy as np
from PySide6.QtCore import Qt, QPointF, QRectF, QSignalBlocker
from PySide6.QtGui import QColor, QPainter, QPainterPath, QPen, QShortcut, QKeySequence
from PySide6.QtWidgets import (QCheckBox, QComboBox, QDialog, QDoubleSpinBox, QHBoxLayout,
                               QLabel, QPushButton, QVBoxLayout, QWidget)
from . import tuning
from .theme import current_colors


def offset(f, nodes):
    if not nodes:
        return np.zeros_like(f, dtype=float)
    anchors = {20.: 0., 20000.: 0., **dict(nodes)}
    x, y = np.asarray(sorted(anchors.items())).T
    return np.interp(np.log2(np.maximum(f, 1)), np.log2(x), y)


class Canvas(QWidget):
    def __init__(self, editor):
        super().__init__()
        self.editor = editor
        self.setMinimumSize(460, 225)
        self.setMouseTracking(True)
        self.dragging = False
        self.cursor_point = None

    def area(self):
        return QRectF(49, 15, self.width() - 78, self.height() - 47)

    def xy(self, hz, db):
        r = self.area()
        return QPointF(r.left() + log10(hz / 20) * r.width() / 3, r.center().y() - db * r.height() / 36)

    def values(self, point):
        r = self.area()
        return (round(20 * 10 ** (3 * min(1, max(0, (point.x() - r.left()) / r.width()))), 1),
                (r.center().y() - point.y()) * 36 / r.height())

    def nearest(self, point):
        for i, node in reversed(list(enumerate(self.editor.nodes))):
            if (self.xy(*self.editor.coords(node)) - point).manhattanLength() <= 15:
                return i
        return -1

    def mouseDoubleClickEvent(self, event):
        e = self.editor
        if event.button() == Qt.LeftButton and self.area().contains(event.position()) and self.nearest(event.position()) < 0:
            e.add(*self.values(event.position()))

    def mousePressEvent(self, event):
        e = self.editor
        e.selected = self.nearest(event.position())
        if e.selected >= 0:
            if event.button() == Qt.RightButton:
                e.remove()
            else:
                e.remember()
                self.dragging = True
        e.sync()

    def mouseMoveEvent(self, event):
        self.cursor_point = event.position()
        e = self.editor
        if self.dragging and e.selected >= 0:
            hz, db = self.values(event.position())
            e.move_node(hz, db)
        self.update()

    def mouseReleaseEvent(self, event):
        self.dragging = False

    def leaveEvent(self, event):
        self.cursor_point = None
        self.update()

    def wheelEvent(self, event):
        e = self.editor
        i = self.nearest(event.position())
        if i >= 0 and not e.target and event.angleDelta().y():
            e.selected = i
            e.sync()
            e.q.setValue(e.q.value() * (1.12 if event.angleDelta().y() > 0 else 1 / 1.12))
            event.accept()
        else:
            event.ignore()

    def paintEvent(self, event):
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        c = current_colors()
        r = self.area()
        e = self.editor
        p.fillRect(r, QColor(c["field"]))
        for hz in (20, 50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000):
            x = self.xy(hz, 0).x()
            p.setPen(QColor(c["grid"]))
            p.drawLine(self.xy(hz, -18), self.xy(hz, 18))
            p.setPen(QColor(c["muted"]))
            p.drawText(QRectF(x - 22, r.bottom() + 4, 44, 21), Qt.AlignCenter,
                       str(hz) if hz < 1000 else f"{hz // 1000}k")
        for db in range(-18, 19, 6):
            y = self.xy(20, db).y()
            p.setPen(QColor(c["grid" if db else "zero"]))
            p.drawLine(self.xy(20, db), self.xy(20000, db))
            p.setPen(QColor(c["muted"]))
            p.drawText(QRectF(0, y - 10, 44, 20), Qt.AlignCenter, f"{db:+d}")
        p.save()
        p.setClipRect(r)
        for color, values in e.curves():
            line = QPainterPath(self.xy(20, values[0]))
            for hz, db in zip(e.grid[1:], values[1:]):
                line.lineTo(self.xy(hz, db))
            p.setPen(QPen(QColor(c[color]), 1.9))
            p.drawPath(line)
        if self.cursor_point and r.contains(self.cursor_point):
            x, y = self.cursor_point.x(), self.cursor_point.y()
            p.setPen(QPen(QColor(c["muted"]), 1, Qt.DotLine))
            p.drawLine(QPointF(x, r.top()), QPointF(x, r.bottom()))
            p.drawLine(QPointF(r.left(), y), QPointF(r.right(), y))
            hz, db = self.values(self.cursor_point)
            p.drawText(r.adjusted(8, 6, -8, -6), Qt.AlignRight | Qt.AlignTop, f"{hz:g} Hz    {db:+.1f} dB")
        p.restore()
        for i, node in enumerate(e.nodes):
            point = self.xy(*e.coords(node))
            p.setPen(QPen(QColor(c["text"]), 1.5))
            color = "target" if e.target else {"L": "left", "R": "right", "all": "corr"}[node.channel]
            p.setBrush(QColor(c["disabled" if i in e.muted else color]))
            radius = 7 if e.selected == i else 5
            p.drawEllipse(point, radius, radius)
        p.end()


class Editor(QDialog):
    def __init__(self, w, target):
        super().__init__(w)
        self.target = target
        self.setWindowTitle("目标曲线 · 自定义偏移" if target else "参数均衡 · 手动 PEQ")
        self.resize(930, 540)
        self.grid = np.geomspace(20, 20000, 800)
        self.nodes = list(w._target_nodes if target else w._manual_filters)
        self.muted = set() if target else {i for i, n in enumerate(self.nodes) if n in w._disabled_manual_filters}
        self.selected = -1
        self.undo, self.redo = [], []
        eq, m = w.current_eq, w.measurement
        self.fs = m["fs"]
        if target:
            self.base = np.interp(self.grid, eq["f"], eq["target"] - offset(eq["f"], self.nodes))
            self.measured = np.interp(self.grid, m["f"], w._smoothed_response(m, 12) - w._response_reference(12))
        else:
            self.base = [np.interp(self.grid, eq["f"], curve) - tuning.combined_response(
                self.grid, self.active(), self.fs, name) for curve, name in zip(eq["channel_corr"], ("L", "R"))]
        box = QVBoxLayout(self)
        title = QLabel("主听位实测  /  基础目标  /  自定义目标" if target else "左、右声道总 EQ · 圆点表示单段增益 · 灰色表示旁路")
        title.setObjectName("sectionTitle")
        box.addWidget(title)
        help_text = QLabel("双击添加，拖动调整频率和增益，右键删除。" +
                           ("偏移相对基础目标，20 Hz 和 20 kHz 默认回到零偏移。确认后重新拟合已有方案。"
                            if target else "在节点上滚动调整 Q 值。确认后仅更新预览。"))
        help_text.setWordWrap(True)
        box.addWidget(help_text)
        self.canvas = Canvas(self)
        box.addWidget(self.canvas, 1)
        row = QHBoxLayout()
        box.addLayout(row)
        def spin(low, high, suffix, step):
            widget = QDoubleSpinBox()
            widget.setDecimals(2 if step == .01 else 1)
            widget.setRange(low, high)
            widget.setSingleStep(step)
            widget.setSuffix(suffix)
            row.addWidget(widget)
            return widget
        self.hz = spin(20, 20000, " Hz", 1)
        bound = 6 if target else 12
        self.gain = spin(-bound, bound, " dB 偏移" if target else " dB", .1)
        self.q = spin(.1, 20, " Q", .01)
        self.channel = QComboBox()
        self.channel.addItems(["双声道", "左声道", "右声道"])
        self.enabled = QCheckBox("启用")
        for widget in (self.channel, self.enabled):
            row.addWidget(widget)
        for widget in (self.q, self.channel, self.enabled):
            widget.setVisible(not target)
        self.fields = self.hz, self.gain, self.q, self.channel, self.enabled
        for widget in self.fields[:3]:
            widget.setKeyboardTracking(False)
            widget.valueChanged.connect(self.edit)
        self.channel.currentIndexChanged.connect(self.edit)
        self.enabled.toggled.connect(self.edit)
        self.status = QLabel()
        box.addWidget(self.status)
        row = QHBoxLayout()
        box.addLayout(row)
        for label, slot in (("添加", self.add_default), ("删除", self.remove), ("清空", self.clear),
                            ("撤销", self.back), ("重做", self.forward), ("取消", self.reject), ("更新预览", self.accept)):
            button = QPushButton(label)
            button.setAutoDefault(False)
            if label == "更新预览":
                button.setObjectName("primary")
                self.confirm = button
            button.clicked.connect(slot)
            row.addWidget(button)
        QShortcut(QKeySequence.Undo, self, activated=self.back)
        QShortcut(QKeySequence.Redo, self, activated=self.forward)
        self.sync()

    def active(self):
        return [p for i, p in enumerate(self.nodes) if i not in self.muted]

    def curves(self):
        if self.target:
            return [("smooth", self.measured), ("raw", self.base),
                    ("target", self.base + offset(self.grid, self.nodes))]
        return [(color, base + tuning.combined_response(self.grid, self.active(), self.fs, ch))
                for base, color, ch in zip(self.base, ("left", "right"), ("L", "R"))]

    def at(self, hz):
        return float(np.interp(hz, self.grid, self.base)) if self.target else 0.

    def coords(self, node):
        return (node[0], self.at(node[0]) + node[1]) if self.target else (node.frequency, node.gain)

    def snapshot(self):
        return self.nodes.copy(), self.muted.copy(), self.selected

    def remember(self):
        self.undo.append(self.snapshot())
        self.undo = self.undo[-80:]
        self.redo.clear()

    def transfer(self, source, dest):
        if source:
            dest.append(self.snapshot())
            self.nodes, self.muted, self.selected = source.pop()
            self.sync()

    def back(self):
        self.transfer(self.undo, self.redo)

    def forward(self):
        self.transfer(self.redo, self.undo)

    def add_default(self):
        occupied = {self.coords(n)[0] for n in self.nodes}
        hz = next(x for x in range(1000, 1100) if x not in occupied)
        self.add(hz, self.at(hz))

    def add(self, hz, db):
        if len(self.nodes) >= (32 if self.target else 12):
            self.status.setText("已达到节点数量上限。")
            return
        self.remember()
        self.selected = len(self.nodes)
        self.nodes.append((hz, 0) if self.target else tuning.PeakFilter(hz, 0, 1))
        self.move_node(hz, db)

    def move_node(self, hz, db):
        limit = 6 if self.target else 12
        gain = round(min(limit, max(-limit, db - self.at(hz))), 1)
        self.nodes[self.selected] = ((hz, gain) if self.target else
                                     replace(self.nodes[self.selected], frequency=hz, gain=gain))
        self.sync()

    def edit(self):
        i = self.selected
        if i < 0:
            return
        self.remember()
        hz, gain = self.hz.value(), self.gain.value()
        if self.target:
            self.nodes[i] = (hz, gain)
        else:
            self.nodes[i] = tuning.PeakFilter(hz, gain, self.q.value(), ("all", "L", "R")[self.channel.currentIndex()])
            (self.muted.discard if self.enabled.isChecked() else self.muted.add)(i)
        self.sync()

    def remove(self):
        if self.selected >= 0:
            self.remember()
            self.nodes.pop(self.selected)
            self.muted = {i - int(i > self.selected) for i in self.muted if i != self.selected}
            self.selected = -1
            self.sync()

    def clear(self):
        self.remember()
        self.nodes, self.muted, self.selected = [], set(), -1
        self.sync()

    def sync(self):
        i = self.selected
        for c in self.fields:
            c.setEnabled(i >= 0)
        if i >= 0:
            node = self.nodes[i]
            hz, db = self.coords(node)
            for c, value in zip(self.fields[:3], (hz, db - self.at(hz), 1 if self.target else node.q)):
                with QSignalBlocker(c):
                    c.setValue(value)
            if not self.target:
                with QSignalBlocker(self.channel), QSignalBlocker(self.enabled):
                    self.channel.setCurrentIndex(("all", "L", "R").index(node.channel))
                    self.enabled.setChecked(i not in self.muted)
        keys = [p[0] for p in self.nodes] if self.target else self.nodes
        problem = "存在重复节点，请移动或删除。" if len(set(keys)) != len(keys) else ""
        if not self.target and any(p.frequency >= self.fs / 2 for p in self.active()):
            problem = "滤波器中心频率必须低于采样率的一半。"
        self.confirm.setEnabled(not problem)
        self.status.setText(problem or f"{len(keys)} / {32 if self.target else 12} 个节点    ·    Ctrl+Z 撤销    Ctrl+Y 重做")
        self.canvas.update()


def open_editor(w, target):
    w._recompute()
    if not w.measurement:
        return
    dialog = Editor(w, target)
    if dialog.exec() and dialog.confirm.isEnabled():
        if target:
            w._target_nodes = tuple(sorted(dialog.nodes))
        else:
            w._manual_filters = dialog.nodes
            w._disabled_manual_filters = {dialog.nodes[i] for i in dialog.muted}
        w._recompute()
    dialog.deleteLater()
