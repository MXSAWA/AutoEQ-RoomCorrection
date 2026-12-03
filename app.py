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
QWidget { background: #11121a; color: #f0eff6; font-size: 13px; }
QWidget:disabled { color: #9293a6; }
QLabel { background: transparent; }
QStatusBar { color: #abadc0; padding-top: 3px; }
QFrame#sidebar, QWidget[workspacePage="true"], QWidget#workspaceBody { background: transparent; border: none; }
QDialog { background: #191a25; }

QFrame#header {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0, stop:0 #262d40, stop:0.36 #232738, stop:0.74 #211f30, stop:1 #2a233b);
    border: 1px solid #414258; border-top-color: #54536b; border-radius: 19px;
}
QLabel#appTitle { font-family: "Segoe UI"; font-size: 31px; font-weight: 700; color: #faf7ff; }
QLabel#brandSubtitle { color: #c5c5d8; font-size: 12px; }
QLabel#workspaceTitle { font-size: 25px; font-weight: 700; color: #fcf9ff; }
QLabel#sectionTitle { font-size: 14px; font-weight: 600; color: #f4f1fb; }
QLabel#hint, QLabel#levelCheckStatus { color: #b3b5c9; }
QLabel#levelCheckStatus[state="ok"] { color: #a6ecdd; }
QLabel#levelCheckStatus[state="failed"] { color: #ffbda8; }
QLabel#eqBadge {
    background: #353044; color: #d9d0ed; border: 1px solid #524964;
    border-radius: 15px; padding: 6px 11px;
}
QLabel#eqBadge[state="on"] { background: #23483f; color: #b8f8e7; border-color: #407569; }

QFrame#workspaceHero, QFrame#planSurface {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 #272837, stop:0.6 #22232f, stop:1 #21212d);
    border: 1px solid #36374a; border-top-color: #45465a; border-radius: 17px;
}
QFrame#planSurface { background: #242532; }
QLabel#planTitle, QLabel#dialogTitle { font-size: 18px; font-weight: 700; color: #f7f4fe; }
QLabel#planPhase { background: #3b3650; color: #e4dafb; border-radius: 9px; padding: 3px 8px; }
QLabel#planMetrics { color: #eeebf7; font-weight: 600; }
QFrame#pointCard, QFrame#filterPanel { background: #232431; border: 1px solid #36384a; border-radius: 13px; }
QFrame#pointCard[state="complete"] { background: #22332f; border-color: #3b5c52; }
QFrame#pointCard[state="active"] { background: #263e3d; border-color: #85d6c4; }
QFrame#measureStrip, QLabel#workActivity { background: #233831; border: 1px solid #45685d; border-radius: 11px; }
QLabel#workActivity { color: #c3ebe0; padding: 7px 10px; }
QLabel#pointName { font-weight: 600; color: #f5f1fa; }
QLabel#pointState { color: #b9b7cb; font-size: 12px; }
QLabel#pointState[state="active"], QLabel#pointState[state="complete"] { color: #a6ecdd; }
QLabel#pointState[state="stale"] { color: #ffd19d; }

QScrollArea#sidebarScroll { background: transparent; border: none; }
QSplitter#panelSplitter::handle:horizontal {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0,
        stop:0 transparent, stop:0.40 transparent, stop:0.41 #484758, stop:0.59 #484758, stop:0.60 transparent, stop:1 transparent);
}
QSplitter#panelSplitter::handle:horizontal:hover, QSplitter#panelSplitter::handle:horizontal:pressed {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0,
        stop:0 transparent, stop:0.31 transparent, stop:0.32 #a7eddc, stop:0.68 #a7eddc, stop:0.69 transparent, stop:1 transparent);
}
QSplitter#panelSplitter::handle:vertical {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1,
        stop:0 transparent, stop:0.40 transparent, stop:0.41 #484758, stop:0.59 #484758, stop:0.60 transparent, stop:1 transparent);
}
QSplitter#panelSplitter::handle:vertical:hover, QSplitter#panelSplitter::handle:vertical:pressed {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1,
        stop:0 transparent, stop:0.31 transparent, stop:0.32 #a7eddc, stop:0.68 #a7eddc, stop:0.69 transparent, stop:1 transparent);
}

QGroupBox { background: #1e202b; border: 1px solid #343548; border-radius: 13px; margin-top: 9px; padding-top: 8px; }
QGroupBox::title { subcontrol-origin: margin; color: #e8e4f2; font-weight: 600; left: 12px; padding: 0 5px; }
QPushButton { background: #2d2e3d; border: 1px solid #45465a; border-radius: 10px; padding: 7px 10px; min-height: 16px; }
QPushButton:hover { background: #3a3b4e; border-color: #686883; }
QPushButton:pressed { background: #232431; border-color: #56566d; }
QPushButton:checked { background: #384457; border-color: #6a7b90; }
QPushButton:disabled { color: #9293a6; background: #232430; border-color: #35364a; }
QPushButton#primary, QPushButton#measureAction {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0, stop:0 #b1f3d9, stop:1 #aaddf6);
    color: #142b34; border-color: #bdebeb; font-weight: 700;
}
QPushButton#primary:hover, QPushButton#measureAction:hover { background: #ccf7ed; border-color: #dcfff7; }
QPushButton#primary:pressed, QPushButton#measureAction:pressed { background: #86cbbd; border-color: #99e2d1; }
QPushButton#primary:disabled, QPushButton#measureAction:disabled {
    background: #2b4244; color: #b0c1c4; border-color: #426166;
}
QPushButton#eqToggle { color: #c5ebe5; border-color: #466663; background: #293b3c; }
QPushButton#eqToggle:hover { background: #34504e; }
QPushButton#eqToggle:disabled { color: #9293a6; border-color: #37394c; background: #242633; }
QPushButton[disclosure="true"] { text-align: left; background: #252633; color: #d1cfdf; border-color: #393a4c; }
QPushButton[disclosure="true"]:hover { background: #333447; }

QFrame#segmentedTrack, QTabBar#primaryTabs, QTabBar#analysisTabs {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 #282936, stop:1 #20212d);
    border: 1px solid #363747; border-radius: 14px;
}
QFrame#segmentedTrack[compact="true"] { border-radius: 12px; }
QPushButton#workflowStep, QPushButton#viewSegment, QPushButton#auditionMode {
    background: transparent; color: #c9c8da; border-color: transparent; padding: 6px;
}
QPushButton#workflowStep:hover, QPushButton#viewSegment:hover, QPushButton#auditionMode:hover {
    background: #38394b; color: #fcf9ff;
}
QPushButton#workflowStep:pressed, QPushButton#viewSegment:pressed, QPushButton#auditionMode:pressed {
    background: #323345;
}
QPushButton#workflowStep:checked, QPushButton#viewSegment:checked, QPushButton#auditionMode:checked {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #4a4960, stop:1 #3a3b50);
    color: #ffffff; border-color: #62617a; font-weight: 600;
}
QPushButton#workflowStep[recommended="true"] { color: #b5f5e4; }
QPushButton#auditionMode:checked { background: #33534e; border-color: #5b9688; color: #d4fff2; }
QPushButton#auditionMode:disabled { color: #9293a6; background: transparent; border-color: transparent; }

QComboBox, QSpinBox, QDoubleSpinBox, QLineEdit {
    background: #171822; border: 1px solid #45465a; border-radius: 8px;
    padding: 5px 8px; selection-background-color: #514a6c; selection-color: #ffffff;
}
QDoubleSpinBox { padding-left: 4px; padding-right: 22px; }
QDoubleSpinBox::up-button, QDoubleSpinBox::down-button { subcontrol-origin: padding; width: 21px; }
QComboBox:hover, QSpinBox:hover, QDoubleSpinBox:hover { border-color: #65657e; }
QComboBox::drop-down { subcontrol-origin: padding; width: 21px; border: none; background: transparent; }
QComboBox QAbstractItemView, QMenu {
    background: #262735; color: #f0edf8; border: 1px solid #52536b;
    selection-background-color: #4b4862; selection-color: #ffffff;
}
QMenu::item { padding: 5px 22px 5px 10px; }
QMenu::item:selected { background: #4b4862; }
QMenu::item:disabled { color: #9293a6; }
QDoubleSpinBox[tuningEdited="true"], QComboBox[tuningEdited="true"] { border-color: #e2ba86; }
QSlider[tuningEdited="true"]::handle:horizontal { background: #e2ba86; }

QTabWidget::pane { background: transparent; border: none; }
QTabWidget#mainNavigation::pane { padding-top: 7px; }
QTabWidget#analysisNavigation::tab-bar { left: 14px; }
QTabBar::tab {
    background: transparent; color: #c9c8da; border: 1px solid transparent; border-radius: 10px;
    margin: 4px 1px; padding: 5px 12px;
}
QTabBar#primaryTabs::tab { padding: 7px 15px; }
QTabBar::tab:first { margin-left: 5px; }
QTabBar::tab:last { margin-right: 5px; }
QTabBar::tab:hover { background: #38394c; color: #ffffff; }
QTabBar::tab:selected {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #4b4b63, stop:1 #3a3b51);
    color: #ffffff; border-color: #676581; font-weight: 600;
}
QTabBar::tab:focus, QPushButton:focus, QPushButton#workflowStep:focus, QPushButton#viewSegment:focus,
QPushButton#auditionMode:focus, QPushButton#eqToggle:focus, QPushButton#primary:focus, QPushButton#measureAction:focus,
QComboBox:focus, QSpinBox:focus, QDoubleSpinBox:focus, QLineEdit:focus, QCheckBox:focus {
    border-color: #a6ecd9;
}

QSlider { background: transparent; }
QSlider::groove:horizontal, QSlider::add-page:horizontal { height: 4px; background: #414256; border-radius: 2px; }
QSlider::sub-page:horizontal { background: #8ddcc9; border-radius: 2px; }
QSlider::handle:horizontal { width: 14px; height: 14px; margin: -6px 0; border: 1px solid #62657b; border-radius: 8px; background: #f3f2fa; }
QSlider::handle:horizontal:hover, QSlider::handle:horizontal:focus { background: #b1f3df; border-color: #b1f3df; }
QSlider::handle:horizontal:disabled { background: #7d8095; }
QProgressBar { background: #1a222a; color: #f7f5ff; border: 1px solid #43545a;
    border-radius: 8px; text-align: center; min-height: 15px; }
QProgressBar::chunk { background: #2b7165; border-radius: 7px; }
QTableWidget { background: #191a25; alternate-background-color: #232431; selection-background-color: #41425a;
    border: 1px solid #3a3b50; border-radius: 8px; gridline-color: #363747; }
QHeaderView::section { background: #2b2c3c; color: #e6e1f0; border: none;
    border-bottom: 1px solid #454658; padding: 5px 6px; }
QPlainTextEdit, QTextBrowser { background: #161722; border: 1px solid #3b3c50; border-radius: 11px; padding: 8px; }
QPlainTextEdit { font-family: Consolas; }
QScrollBar:vertical { background: transparent; width: 8px; margin: 0; }
QScrollBar::handle:vertical { background: #55566c; border-radius: 4px; min-height: 30px; }
QScrollBar::add-line:vertical, QScrollBar::sub-line:vertical { height: 0; }
QScrollBar::add-page:vertical, QScrollBar::sub-page:vertical { background: transparent; }
QScrollBar:horizontal { background: transparent; height: 8px; margin: 0; }
QScrollBar::handle:horizontal { background: #55566c; border-radius: 4px; min-width: 30px; }
QScrollBar::add-line:horizontal, QScrollBar::sub-line:horizontal { width: 0; }
QScrollBar::add-page:horizontal, QScrollBar::sub-page:horizontal { background: transparent; }
QScrollBar::handle:hover { background: #83839e; }
QCheckBox { spacing: 7px; background: transparent; }
QCheckBox#preferenceSwitch::indicator { width: 34px; height: 20px; border: none; background: transparent; }
QToolTip { background: #36364c; color: #fbf7ff; border: 1px solid #666682; padding: 6px; }
"""


def configure_font(app):
    from PySide6.QtGui import QFont, QFontDatabase

    font_path = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts", "msyh.ttc")
    if os.path.isfile(font_path):
        QFontDatabase.addApplicationFont(font_path)
    app.setFont(QFont("Microsoft YaHei", 9))


def configure_style(app):
    from PySide6.QtGui import QColor, QPalette

    app.setStyle("Fusion")
    palette = app.palette()
    colors = {
        QPalette.Window: "#11121a",
        QPalette.WindowText: "#f0eff6",
        QPalette.Base: "#171822",
        QPalette.AlternateBase: "#232431",
        QPalette.Text: "#f0eff6",
        QPalette.Button: "#2d2e3d",
        QPalette.ButtonText: "#f0eff6",
        QPalette.Highlight: "#514a6c",
        QPalette.HighlightedText: "#ffffff",
        QPalette.PlaceholderText: "#abaec3",
    }
    for role, color in colors.items():
        palette.setColor(role, QColor(color))
    for role in (QPalette.WindowText, QPalette.Text, QPalette.ButtonText):
        palette.setColor(QPalette.Disabled, role, QColor("#9293a6"))
    app.setPalette(palette)
    app.setStyleSheet(QSS)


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
    translator = QTranslator(app)
    translations = QLibraryInfo.path(QLibraryInfo.LibraryPath.TranslationsPath)
    if translator.load("qtbase_zh_CN", translations):
        app.installTranslator(translator)
    configure_font(app)
    configure_style(app)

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
