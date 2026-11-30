"""离屏生成界面预览，不播放音频、不修改系统 EQ。"""
import os
import sys
from pathlib import Path

os.environ["QT_QPA_PLATFORM"] = "offscreen"
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from PySide6.QtGui import QFont
from PySide6.QtWidgets import QApplication
from app import QSS, configure_font
from room_eq.main_window import MainWindow

app = QApplication([])
app.setStyle("Fusion")
configure_font(app)
app.setStyleSheet(QSS)
window = MainWindow()
window.show()
app.processEvents()
out = ROOT / "outputs"
window.grab().save(str(out / "UI_启动.png"))
window._run_demo()
window.tabs.setCurrentIndex(1)
app.processEvents()
window.grab().save(str(out / "UI_演示.png"))
window.resize(1080, 680)
window.btn_advanced.setChecked(True)
app.processEvents()
window.grab().save(str(out / "UI_紧凑.png"))
for index, name in ((2, "频谱"), (3, "试听"), (4, "配置"), (5, "帮助")):
    window.tabs.setCurrentIndex(index)
    app.processEvents()
    window.grab().save(str(out / f"UI_{name}.png"))
print("UI_PREVIEW_OK")
window.close()
