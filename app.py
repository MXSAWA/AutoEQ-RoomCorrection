"""AutoEQ 入口。"""

from __future__ import annotations

import os
import sys
import tempfile

# 嵌入式 Python 的隔离模式不会自动加入脚本目录，这里手动补上，
# 保证从任意工作目录启动都能找到 room_eq 包（打包成 exe 后无影响）。
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from room_eq import APP_NAME


def resource_path(name: str) -> str:
    """打包后从临时解包目录读取资源，源码运行时从项目目录读取。"""
    base = getattr(sys, "_MEIPASS", None) or os.path.dirname(os.path.abspath(__file__))
    return os.path.join(base, name)


def _set_windows_app_id() -> None:
    """设置任务栏身份，避免显示成 Python 图标并让窗口正确分组。"""
    if not sys.platform.startswith("win"):
        return
    try:
        import ctypes

        ctypes.windll.shell32.SetCurrentProcessExplicitAppUserModelID(
            "RoomEQ.SoundCorrection.1"
        )
    except Exception:
        pass


QSS = """
QWidget { background: #0c1422; color: #dce8f6; font-size: 13px; }
QStatusBar { background: #0c1422; color: #91a8bf; padding-top: 3px; }
QFrame#sidebar, QWidget[workspacePage="true"] { background: transparent; border: none; }
QFrame#header, QFrame#workspaceHero {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 #192e46, stop:0.55 #11213a, stop:1 #0e1c2d);
    border: 1px solid #2c425b; border-radius: 14px;
}
QLabel { background: transparent; }
QLabel#appTitle { font-family: "Segoe UI"; font-size: 31px; font-weight: 700; color: #f4faff; }
QLabel#brandSubtitle { color: #9cb5cd; font-size: 12px; }
QLabel#workspaceTitle { font-size: 24px; font-weight: 700; color: #eef8ff; }
QLabel#sectionTitle { font-size: 14px; font-weight: 600; color: #e3effc; }
QLabel#hint { color: #9bb2cb; }
QLabel#workActivity { color: #bee3ea; background: #102337; border: 1px solid #203b53;
    border-radius: 8px; padding: 7px 10px; }
QLabel#levelCheckStatus { color: #9bb2cb; }
QLabel#levelCheckStatus[state="ok"] { color: #80efcf; }
QLabel#levelCheckStatus[state="failed"] { color: #ffb797; }
QLabel#eqBadge { background: #15243a; color: #a5bed6; border: 1px solid #334d65;
    border-radius: 15px; padding: 6px 11px; }
QLabel#eqBadge[state="on"] { background: #10352f; color: #81f6d5; border-color: #2a6e65; }
QFrame#pointCard, QFrame#filterPanel { background: #121f32; border: 1px solid #273a52; border-radius: 10px; }
QFrame#pointCard[state="complete"] { background: #122d33; border-color: #275459; }
QFrame#pointCard[state="active"] { background: #143e46; border-color: #68e8d1; }
QFrame#measureStrip { background: #132d40; border: 1px solid #347071; border-radius: 9px; }
QLabel#pointName { font-weight: 600; color: #e5f1fc; }
QLabel#pointState { color: #97afc8; font-size: 12px; }
QLabel#pointState[state="active"], QLabel#pointState[state="complete"] { color: #80efcf; }
QLabel#pointState[state="stale"] { color: #ffc48c; }
QScrollArea#sidebarScroll { background: transparent; border: none; }
QSplitter#panelSplitter::handle:horizontal {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0,
        stop:0 #0c1422, stop:0.40 #0c1422, stop:0.41 #3b5871, stop:0.59 #3b5871, stop:0.60 #0c1422, stop:1 #0c1422);
}
QSplitter#panelSplitter::handle:horizontal:hover,
QSplitter#panelSplitter::handle:horizontal:pressed {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0,
        stop:0 #0c1422, stop:0.31 #0c1422, stop:0.32 #65ead2, stop:0.68 #65ead2, stop:0.69 #0c1422, stop:1 #0c1422);
}
QSplitter#panelSplitter::handle:vertical {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1,
        stop:0 #0c1422, stop:0.40 #0c1422, stop:0.41 #3b5871, stop:0.59 #3b5871, stop:0.60 #0c1422, stop:1 #0c1422);
}
QSplitter#panelSplitter::handle:vertical:hover,
QSplitter#panelSplitter::handle:vertical:pressed {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1,
        stop:0 #0c1422, stop:0.31 #0c1422, stop:0.32 #65ead2, stop:0.68 #65ead2, stop:0.69 #0c1422, stop:1 #0c1422);
}
QGroupBox { background: #121f32; border: 1px solid #283b53; border-radius: 11px;
    margin-top: 9px; padding-top: 8px; }
QGroupBox::title { color: #c7dded; font-size: 13px; font-weight: 600; left: 11px; padding: 0 5px; }
QPushButton { background: #192a41; border: 1px solid #304960; border-radius: 8px;
    padding: 7px 10px; min-height: 16px; }
QPushButton:hover { background: #203a53; border-color: #5685a6; }
QPushButton:pressed { background: #14273d; }
QPushButton:checked, QPushButton:focus { border-color: #65ead2; }
QPushButton:checked { background: #183c49; }
QPushButton:disabled { color: #788ea5; background: #142034; border-color: #28374b; }
QPushButton#workflowStep:checked { background: #173748; color: #e5f6ff; border-color: #538798; }
QPushButton#workflowStep[recommended="true"] { border-color: #65ead2; color: #9af5e2; }
QPushButton#viewSegment { background: #122034; border-color: #2a3c52; padding: 6px 6px; }
QPushButton#viewSegment:hover { background: #1a3046; }
QPushButton#viewSegment:checked { background: #223c50; border-color: #5e8296; color: #ecfbff; font-weight: 600; }
QPushButton#viewSegment:focus, QPushButton#workflowStep:focus { border-color: #a1f6e6; }
QPushButton#primary, QPushButton#measureAction {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0, stop:0 #67f1d4, stop:1 #55c9f8);
    color: #092233; border: 1px solid #64e8d5; font-weight: 700;
}
QPushButton#primary:hover, QPushButton#measureAction:hover { background: #98f6e3; border-color: #98f6e3; }
QPushButton#primary:disabled, QPushButton#measureAction:disabled {
    background: #173942; color: #88adb4; border-color: #2d5660;
}
QPushButton#eqToggle { color: #b6e9e9; border-color: #417080; background: #142d3b; }
QPushButton#eqToggle:disabled { color: #788ea5; border-color: #293b51; background: #17263a; }
QPushButton[disclosure="true"] { text-align: left; background: #101c2d; color: #aec6dc; border-color: #283d56; }
QPushButton[disclosure="true"]:hover, QPushButton[disclosure="true"]:focus { border-color: #65ead2; }
QDoubleSpinBox[tuningEdited="true"], QComboBox[tuningEdited="true"] { border-color: #d4a462; }
QSlider[tuningEdited="true"]::handle:horizontal { background: #d4a462; }
QComboBox, QSpinBox, QDoubleSpinBox { background: #0d192b; border: 1px solid #304962;
    border-radius: 7px; padding: 5px 8px; selection-background-color: #255366; }
QComboBox:focus, QSpinBox:focus, QDoubleSpinBox:focus { border-color: #65ead2; }
QDoubleSpinBox { padding-left: 4px; padding-right: 22px; }
QDoubleSpinBox::up-button, QDoubleSpinBox::down-button { subcontrol-origin: padding; width: 21px; }
QComboBox QAbstractItemView { background: #14263b; selection-background-color: #255366; }
QTabWidget::pane { background: #101b2e; border: 1px solid #263b53; border-radius: 13px; top: 0; }
QTabBar::tab { background: #111e31; color: #9eb8d2; padding: 8px 5px;
    border: 1px solid #22354e; border-radius: 8px; margin: 0 2px 6px 0; }
QTabBar::tab:selected { background: #173748; color: #87f2da; border-color: #3e817f; font-weight: 600; }
QTabBar::tab:hover { color: #e5fbff; border-color: #52839a; }
QTabWidget#mainNavigation > QTabBar::tab {
    background: #122033; color: #afc5dc; padding: 8px 14px; border-radius: 9px;
}
QTabWidget#mainNavigation > QTabBar::tab:selected {
    background: #1d3a4f; color: #d9fff3; border-color: #4d8b90; font-weight: 600;
}
QTabWidget#analysisNavigation::pane { background: transparent; border: none; }
QTabWidget#analysisNavigation > QTabBar::tab { padding: 5px 10px; margin: 5px 4px 0 0; }
QFrame#planSurface { background: #142338; border: 1px solid #2d475f; border-radius: 14px; }
QLabel#planTitle { font-size: 16px; font-weight: 700; color: #edf7ff; }
QLabel#planPhase { background: #203c4c; color: #c4f5ec; border-radius: 8px; padding: 3px 8px; }
QLabel#planMetrics { color: #e2eefb; font-weight: 600; }
QSlider::groove:horizontal { height: 4px; background: #2a405b; border-radius: 2px; }
QSlider::sub-page:horizontal { background: #4bceb9; border-radius: 2px; }
QSlider::handle:horizontal { width: 14px; height: 14px; margin: -5px 0; border-radius: 7px; background: #85f1d8; }
QProgressBar { background: #101c30; color: #e6f7ff; border: 1px solid #304962;
    border-radius: 6px; text-align: center; min-height: 15px; }
QProgressBar::chunk { background: #268783; border-radius: 5px; }
QTableWidget { background: #0e192b; alternate-background-color: #132137;
    border: 1px solid #263e56; border-radius: 6px; gridline-color: #273e55; }
QHeaderView::section { background: #192b42; color: #b5cce4; border: none;
    border-bottom: 1px solid #314a61; padding: 5px 6px; }
QPlainTextEdit, QTextBrowser { background: #0d192b; border: 1px solid #283e56; border-radius: 8px; padding: 10px; }
QScrollBar:vertical { background: #0c1422; width: 7px; margin: 0; }
QScrollBar::handle:vertical { background: #395570; border-radius: 3px; min-height: 30px; }
QScrollBar::add-line:vertical, QScrollBar::sub-line:vertical { height: 0; }
QScrollBar::add-page:vertical, QScrollBar::sub-page:vertical { background: transparent; }
QScrollBar:horizontal { background: #0c1422; height: 7px; margin: 0; }
QScrollBar::handle:horizontal { background: #395570; border-radius: 3px; min-width: 30px; }
QScrollBar::add-line:horizontal, QScrollBar::sub-line:horizontal { width: 0; }
QScrollBar::add-page:horizontal, QScrollBar::sub-page:horizontal { background: transparent; }
QCheckBox { spacing: 6px; background: transparent; }
QCheckBox::indicator { width: 12px; height: 12px; background: #0d192b; border: 1px solid #52718c; border-radius: 3px; }
QCheckBox::indicator:checked { background: #65ead2; border-color: #81f2df; }
QCheckBox::indicator:disabled { background: #18263a; border-color: #3b5269; }
QPlainTextEdit { font-family: Consolas; }
QToolTip { background: #203751; color: #edf6fc; border: 1px solid #57809e; padding: 6px; }
"""


def configure_font(app):
    from PySide6.QtGui import QFont, QFontDatabase

    font_path = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts", "msyh.ttc")
    if os.path.isfile(font_path):
        QFontDatabase.addApplicationFont(font_path)
    app.setFont(QFont("Microsoft YaHei", 9))


def main() -> int:
    argv = list(sys.argv)
    ota_result = next((arg.partition("=")[2] for arg in argv[1:] if arg.startswith("--ota-result=")), "")
    ota_log = next((arg.partition("=")[2] for arg in argv[1:] if arg.startswith("--ota-log=")), "")
    argv = [arg for arg in argv if not arg.startswith(("--ota-result=", "--ota-log="))]
    selftest = "--selftest" in argv
    if selftest:
        argv = [a for a in argv if a != "--selftest"]
        os.environ["QT_QPA_PLATFORM"] = "offscreen"

    _set_windows_app_id()

    from PySide6.QtCore import QEventLoop, QLibraryInfo, QTimer, QTranslator
    from PySide6.QtGui import QIcon
    from PySide6.QtWidgets import QApplication

    app = QApplication(argv)
    app.setApplicationName(APP_NAME)
    app.setApplicationDisplayName(APP_NAME)
    app.setStyle("Fusion")
    translator = QTranslator(app)
    translations = QLibraryInfo.path(QLibraryInfo.LibraryPath.TranslationsPath)
    if translator.load("qtbase_zh_CN", translations):
        app.installTranslator(translator)
    configure_font(app)
    app.setStyleSheet(QSS)

    icon_path = resource_path("app.ico")
    if os.path.exists(icon_path):
        icon = QIcon(icon_path)
        if not icon.isNull():
            app.setWindowIcon(icon)

    splash = None
    if not selftest:
        from room_eq.startup import StartupSplash, startup_animation_enabled

        if startup_animation_enabled(app):
            splash = StartupSplash(app.windowIcon())
            splash.show()
            splash.activateWindow()
            app.processEvents(QEventLoop.ProcessEventsFlag.ExcludeUserInputEvents)

    from room_eq.main_window import MainWindow

    window = MainWindow()
    window.setWindowIcon(app.windowIcon())
    if selftest:
        ok = window.selftest()
        icon_ok = not app.windowIcon().isNull()
        ok = ok and icon_ok
        marker = os.path.join(tempfile.gettempdir(), "roomeq_selftest.txt")
        try:
            with open(marker, "w", encoding="utf-8") as fh:
                fh.write(
                    ("OK" if ok else "FAIL")
                    + f"; eq={window.current_eq is not None}; icon={icon_ok}"
                )
        except OSError:
            pass
        print("SELFTEST", "OK" if ok else "FAIL", f"icon={icon_ok}")
        return 0 if ok else 1

    def show_main_window():
        window.show()
        window.activateWindow()
        if splash is not None:
            splash.close()
        if ota_result in ("success", "failed"):
            window.update_panel.show_result(ota_result, ota_log)
            window.show_updates()
        else:
            QTimer.singleShot(4000, window.update_panel, window.update_panel.startup_check)

    if splash is None:
        show_main_window()
    else:
        splash.finished.connect(show_main_window)
        splash.play()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
