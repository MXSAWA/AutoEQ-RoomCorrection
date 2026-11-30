"""生成多尺寸应用图标 app.ico（16/24/32/48/64/128/256）。

设计：深蓝渐变圆角方块 + 均衡器竖条 + 绿色校正曲线。
小尺寸自动简化（去掉曲线、减少竖条），保证在 16px 下仍然清晰。
"""

from __future__ import annotations

import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from PySide6.QtCore import QBuffer, QIODevice, QPointF, QRectF, Qt  # noqa: E402
from PySide6.QtGui import (  # noqa: E402
    QColor,
    QImage,
    QLinearGradient,
    QPainter,
    QPainterPath,
    QPen,
)

BG_TOP = "#3b82f6"
BG_BOTTOM = "#10275a"
BAR = "#eaf4ff"
BAR_ACCENT = "#7dffb0"
CURVE = "#6ef0a8"


def _rounded_bar(p: QPainter, x: float, h: float, size: float, width: float) -> None:
    radius = width / 2
    y = (size - h) / 2
    p.drawRoundedRect(QRectF(x, y, width, h), radius, radius)


def draw_icon(size: int) -> QImage:
    img = QImage(size, size, QImage.Format_ARGB32)
    img.fill(Qt.transparent)
    p = QPainter(img)
    p.setRenderHint(QPainter.Antialiasing, True)

    margin = size * 0.045
    radius = size * 0.24
    grad = QLinearGradient(0, 0, size, size)
    grad.setColorAt(0.0, QColor(BG_TOP))
    grad.setColorAt(1.0, QColor(BG_BOTTOM))
    p.setBrush(grad)
    p.setPen(Qt.NoPen)
    p.drawRoundedRect(QRectF(margin, margin, size - 2 * margin, size - 2 * margin), radius, radius)

    if size <= 20:
        # 极小尺寸：三根粗竖条，放弃曲线
        p.setBrush(QColor(BAR))
        bar_w = size * 0.16
        gaps = size * 0.10
        heights = (0.34, 0.58, 0.42)
        total = 3 * bar_w + 2 * gaps
        x = (size - total) / 2
        for h_frac in heights:
            _rounded_bar(p, x, size * h_frac, size, bar_w)
            x += bar_w + gaps
        p.end()
        return img

    if size <= 32:
        p.setBrush(QColor(BAR))
        bar_w = size * 0.115
        gaps = size * 0.075
        heights = (0.30, 0.52, 0.40, 0.62)
        total = 4 * bar_w + 3 * gaps
        x = (size - total) / 2
        for i, h_frac in enumerate(heights):
            p.setBrush(QColor(BAR_ACCENT) if i == 3 else QColor(BAR))
            _rounded_bar(p, x, size * h_frac, size, bar_w)
            x += bar_w + gaps
        p.end()
        return img

    # 48px 以上：六根竖条 + 校正曲线
    bar_w = size * 0.085
    gaps = size * 0.055
    heights = (0.30, 0.46, 0.34, 0.62, 0.38, 0.52)
    total = 6 * bar_w + 5 * gaps
    x = (size - total) / 2
    for i, h_frac in enumerate(heights):
        p.setBrush(QColor(BAR_ACCENT) if i == 3 else QColor(BAR))
        _rounded_bar(p, x, size * h_frac, size, bar_w)
        x += bar_w + gaps

    curve = QPainterPath()
    pts = [
        QPointF(size * 0.20, size * 0.36),
        QPointF(size * 0.38, size * 0.62),
        QPointF(size * 0.56, size * 0.44),
        QPointF(size * 0.74, size * 0.66),
        QPointF(size * 0.86, size * 0.40),
    ]
    curve.moveTo(pts[0])
    for pt in pts[1:]:
        curve.lineTo(pt)
    p.setBrush(Qt.NoBrush)
    p.setPen(QPen(QColor(CURVE), max(2.0, size * 0.045), Qt.SolidLine, Qt.RoundCap, Qt.RoundJoin))
    p.drawPath(curve)
    p.end()
    return img


def png_bytes(img: QImage) -> bytes:
    buf = QBuffer()
    buf.open(QIODevice.WriteOnly)
    if not img.save(buf, "PNG"):
        raise RuntimeError("PNG 编码失败")
    data = bytes(buf.data())
    buf.close()
    return data


def write_ico(path: str, sizes: list[int]) -> None:
    """写出多尺寸 ICO（每个尺寸内嵌 PNG，Vista 及以上支持）。"""
    entries = []
    payloads = []
    offset = 6 + 16 * len(sizes)
    for size in sizes:
        png = png_bytes(draw_icon(size))
        width = 0 if size >= 256 else size
        height = 0 if size >= 256 else size
        entries.append(
            struct.pack("<BBBBHHII", width, height, 0, 0, 1, 32, len(png), offset)
        )
        payloads.append(png)
        offset += len(png)
    header = struct.pack("<HHH", 0, 1, len(sizes))
    with open(path, "wb") as fh:
        fh.write(header)
        for entry in entries:
            fh.write(entry)
        for png in payloads:
            fh.write(png)


def main() -> None:
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    out = os.path.join(root, "app.ico")
    sizes = [16, 24, 32, 48, 64, 128, 256]
    write_ico(out, sizes)
    draw_icon(256).save(os.path.join(root, "work", "icon_preview.png"))
    print(f"saved {out}: {os.path.getsize(out)} bytes, sizes={sizes}")


if __name__ == "__main__":
    main()
