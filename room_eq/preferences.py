"""Local listening history, isolated by output. No audio or device names are stored."""
import hashlib
import json
from math import isfinite

from PySide6.QtCore import Qt, QTimer
from PySide6.QtWidgets import QCheckBox, QDialog, QLabel, QMessageBox, QPushButton, QVBoxLayout
from .widgets import SelectBox

NAMES = ("低频", "存在感", "高频")
BOUNDS = ((-6, 6), (-3, 3), (-6, 3))


SCENES = ("日常", "夜间", "专注")


def output_key(w):
    output = w._measurement_setup()[0][0]
    if not output:
        return None
    return "listening/output/" + hashlib.sha256(json.dumps(output).encode()).hexdigest()


def scene(w):
    value = w._settings.value(f"{output_key(w)}/scene", "日常")
    return value if value in SCENES else SCENES[0]


def key(w):
    base = output_key(w)
    label = scene(w)
    return base if not base or label == SCENES[0] else f"{base}/profile-{SCENES.index(label)}"


def steps(profile):
    # Only narrow the search after several consistent choices in the same band.
    result = []
    for i in range(3):
        recent = [row[i] for row in profile["history"][-5:] if row[i] is not None]
        result.append(.5 if len(recent) >= 3 and max(recent) - min(recent) <= 1 else 1.)
    return result


def controls(w):
    return w.spin_tone_low, w.spin_presence, w.spin_tone_high


def read(w):
    k = key(w)
    try:
        data = json.loads(w._settings.value(k, "{}")) if k else {}
        history = data.get("history", [])
        if len(history) > 12:
            raise ValueError
        for row in history:
            if len(row) != 3:
                raise ValueError
            for x, (low, high) in zip(row, BOUNDS, strict=True):
                if x is not None and (type(x) not in (int, float) or not isfinite(x) or not low <= x <= high):
                    raise ValueError
        return {"history": history, "auto": data.get("auto") is True}
    except (TypeError, ValueError, AttributeError):
        return {"history": [], "auto": False}


def learn(profile, original, votes):
    if len(votes) != 6 or any(v not in (-1, 0, 1) for v in votes):
        raise ValueError("需要六轮有效选择。")
    sample = []
    stride = steps(profile)
    for i, (low, high) in enumerate(BOUNDS):
        direction = votes[i]
        sample.append(round(max(low, min(high, original[i] + direction * stride[i])), 1)
                      if direction and votes[i + 3] == direction else None)
    if all(x is None for x in sample):
        return None
    return {**profile, "history": [*profile["history"][-11:], sample]}


def estimate(profile, fallback):
    values, notes = [], []
    for i, name in enumerate(NAMES):
        observations = [(0.8 ** age, row[i]) for age, row in enumerate(reversed(profile["history"]))
                        if row[i] is not None]
        if not observations:
            values.append(fallback[i])
            notes.append(f"{name}    沿用预览  ·  暂无一致选择")
            continue
        weight = sum(w for w, _ in observations)
        center = sum(w * v for w, v in observations) / weight
        spread = sum(w * abs(v - center) for w, v in observations) / weight
        count = len(observations)
        label = "有分歧" if spread > .65 else "较稳定" if count >= 3 else "初步"
        values.append(round(center, 1))
        notes.append(f"{name}    {values[-1]:+.1f} dB  ·  {count} 次  ·  {label}")
    return tuple(values), "\n".join(notes)


def apply(w, profile):
    knobs = controls(w)
    values, _ = estimate(profile, [c.value() for c in knobs])
    for control, value in zip(knobs, values, strict=True):
        control.setValue(value)
    w._recompute()


def dialog(w):
    k = key(w)
    if not k:
        QMessageBox.information(w, "听感档案", "请先选择输出音箱。")
        return
    profile = read(w)
    box = QDialog(w)
    box.setWindowTitle("听感档案 · 当前输出")
    layout = QVBoxLayout(box)
    name = QLabel()
    name.setTextFormat(Qt.PlainText)
    name.setText(w._sel_out_spec()["name"])
    name.setWordWrap(True)
    layout.addWidget(name)
    selector = SelectBox()
    selector.addItems(SCENES)
    selector.setCurrentText(scene(w))
    layout.addWidget(selector)
    layout.addWidget(QLabel("切换场景会记住选择，保持当前音色。每个场景独立学习，音量由你控制。"))
    selector.activated.connect(lambda _: box.done(3))
    _, notes = estimate(profile, [c.value() for c in controls(w)])
    layout.addWidget(QLabel(notes))
    layout.addWidget(QLabel("在「试听 → 偏好盲听」完成比较。保留最近 12 次记录，近期权重更高。"))
    auto = QCheckBox("一键调音后将偏好合入预览")
    auto.setChecked(profile["auto"])
    auto.setEnabled(bool(profile["history"]))
    layout.addWidget(auto)
    load = QPushButton("保存设置并载入预览")
    load.setEnabled(bool(profile["history"]))
    load.clicked.connect(box.accept)
    layout.addWidget(load)
    clear = QPushButton("清除此输出的档案")
    clear.setEnabled(bool(profile["history"]))
    clear.clicked.connect(lambda: box.done(2))
    layout.addWidget(clear)
    close = QPushButton("关闭")
    close.clicked.connect(box.reject)
    layout.addWidget(close)
    result = box.exec()
    if k == key(w) and result == 3:
        w._settings.setValue(f"{output_key(w)}/scene", selector.currentText())
        box.deleteLater()
        QTimer.singleShot(0, w, lambda: dialog(w))
        return
    if k == key(w) and result == QDialog.Accepted:
        profile["auto"] = auto.isChecked()
        w._settings.setValue(k, json.dumps(profile))
        apply(w, profile)
    elif k == key(w) and result == 2 and QMessageBox.question(
            w, "清除档案", "删除此输出的盲听记录和自动载入设置？当前预览保持不变。",
            QMessageBox.Yes | QMessageBox.No, QMessageBox.No) == QMessageBox.Yes:
        w._settings.setValue(k, "{}")
    box.deleteLater()
