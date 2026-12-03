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


def configure_font(app):
    from PySide6.QtGui import QFont, QFontDatabase

    font_path = os.path.join(os.environ.get("WINDIR", r"C:\Windows"), "Fonts", "msyh.ttc")
    if os.path.isfile(font_path):
        QFontDatabase.addApplicationFont(font_path)
    app.setFont(QFont("Microsoft YaHei", 9))


def configure_style(app):
    from room_eq.theme import DEFAULT_THEME, apply_theme

    app.setStyle("Fusion")
    apply_theme(app, DEFAULT_THEME)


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
