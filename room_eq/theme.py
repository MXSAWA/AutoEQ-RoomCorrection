"""AutoEQ's shared palettes for Qt controls and analytical charts."""

from string import Template
import sys

from PySide6.QtCore import Qt
from PySide6.QtGui import QColor, QPalette
from PySide6.QtWidgets import QApplication


DEFAULT_THEME = "dark"

THEMES = {
    "light": {
        "window": "#faf8f6", "panel": "#f2f0ed", "field": "#fcfaf8", "button": "#f3f1ef",
        "hover": "#e9e7e4", "pressed": "#dedbd8", "border": "#d1ceca", "divider": "#d7d6d7",
        "text": "#1b2029", "muted": "#515962", "disabled": "#676d76",
        "accent": "#214bcc", "accent_hover": "#193eaf", "accent_text": "#ffffff", "active": "#dce5fd",
        "active_text": "#173aa6", "active_border": "#dce5fd", "success": "#205b4b", "success_bg": "#e2f0e9",
        "warning": "#8f4f13", "handle": "#969ca7", "switch_knob": "#ffffff",
        "header_fill": "#faf8f6", "workflow_fill": "transparent", "primary_fill": "#214bcc",
        "caption_buttons": {"minimize": ("#f7c549", "#ad7617"),
                            "maximize": ("#62cf8f", "#278455"), "close": ("#ff8590", "#b64e5e")},
        "bg": "#faf8f6", "fg": "#343b46", "grid": "#d9dade", "zero": "#707783",
        "raw": "#777c89", "smooth": "#1749cc", "target": "#a0641e", "corr": "#167854",
        "rta": "#1854a7", "peak": "#65598f", "ref": "#8049a0", "verify": "#b84926",
        "left": "#7653a5", "right": "#a55a2f", "cursor": "#315475",
        "positions": ("#416f99", "#377580", "#508755", "#63769b", "#56867e"),
        "decay": ("#faf8f6", "#cfddfa", "#7296d2", "#275eae", "#13254c"),
    },
    "dark": {
        "window": "#0b1727", "panel": "#122339", "field": "#0e1b2d", "button": "#172c43",
        "hover": "#213c56", "pressed": "#2a4a65", "border": "#365575", "divider": "#29425d",
        "text": "#ecf4ff", "muted": "#aebfd3", "disabled": "#8195ac",
        "accent": "#6ee9f3", "accent_hover": "#a1f4fa", "accent_text": "#081f34", "active": "#194768",
        "active_text": "#d3f6ff", "active_border": "#427fa3", "success": "#aaf3dd", "success_bg": "#17394a",
        "warning": "#ffbd82", "handle": "#516f8d", "switch_knob": "#fbffff",
        "header_fill": "qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 #152c48, stop:1 #0e2036)",
        "caption_buttons": {"minimize": ("#f5c064", "#ffdc94"),
                            "maximize": ("#6fdda9", "#a2efc8"), "close": ("#f78293", "#ffb2bf")},
        "workflow_fill": "qlineargradient(x1:0, y1:0, x2:1, y2:1, stop:0 #11243a, stop:1 #0b1a2c)",
        "primary_fill": "qlineargradient(x1:0, y1:0, x2:1, y2:0, stop:0 #79f4db, stop:1 #4ed5fa)",
        "bg": "#091625", "fg": "#c7d5e7", "grid": "#253950", "zero": "#58718a",
        "raw": "#718ba6", "smooth": "#78f1d9", "target": "#f5c673", "corr": "#87b7ff",
        "rta": "#73d9fc", "peak": "#a3a4bb", "ref": "#c792ea", "verify": "#ffab66",
        "left": "#be94f2", "right": "#f4a76b", "cursor": "#a4d9f4",
        "positions": ("#a5cbe6", "#6ba4b7", "#7cbf9b", "#98a5c7", "#87b3b2"),
        "decay": ("#091625", "#2c4066", "#237f94", "#63d4a9", "#f7d284"),
    },
}


_STYLE = Template("""
QWidget { background: $window; color: $text; font-size: 13px; }
QWidget:disabled { color: $disabled; }
QLabel { background: transparent; }
QDialog, QFrame#settingsDock { background: $window; }
QFrame#header { background: $header_fill; border-bottom: 1px solid $divider; }
QFrame#headerContent, QWidget#windowControls { background: transparent; }
QFrame#header QTabBar { background: transparent; }
QFrame#workflowHeading { background: $workflow_fill; border-radius: 8px; }
QFrame#settingsDock { border-top: 1px solid $divider; }
QFrame#dockDivider, QFrame#sectionRule { background: $divider; }
QFrame#dockDivider { max-width: 1px; min-width: 1px; }
QWidget[workspacePage="true"], QWidget#workspaceBody, QFrame#sidebar,
QWidget#planDock { background: transparent; border: none; }
QScrollArea { border: none; }
QStatusBar { color: $muted; }
QLabel#hint, QLabel#levelCheckStatus, QLabel#pointState { color: $muted; }
QLabel#levelCheckStatus[state="ok"], QLabel#pointState[state="active"],
QLabel#pointState[state="complete"] { color: $success; }
QLabel#levelCheckStatus[state="failed"], QLabel#pointState[state="stale"] { color: $warning; }
QLabel#appTitle { font-family: "Segoe UI"; font-size: 22px; font-weight: 700; }
QLabel#workspaceTitle { font-size: 29px; font-weight: 700; }
QLabel#sectionTitle, QLabel#dialogTitle, QLabel#pointName { font-size: 14px; font-weight: 600; }
QLabel#planPhase { color: $muted; }
QLabel#planMetrics, QLabel#planLegend { font-size: 14px; }
QLabel#eqBadge { background: $panel; color: $muted; border: 1px solid $border; border-radius: 9px; padding: 5px 8px; }
QLabel#eqBadge[state="on"] { background: $success_bg; color: $success; border-color: $success; }
QFrame#measureStrip, QLabel#workActivity { background: $success_bg; border: 1px solid $divider; border-radius: 7px; }
QLabel#workActivity { color: $success; padding: 6px 9px; }
QFrame#workspaceHero, QFrame#pointCard, QFrame#filterPanel {
    background: $panel; border: 1px solid $divider; border-radius: 8px;
}
QFrame#pointCard[state="complete"] { background: $success_bg; }
QFrame#pointCard[state="active"] { background: $active; border-color: $accent; }
QFrame#planSurface { background: transparent; border: none; }
QFrame#segmentedTrack { background: $panel; border: 1px solid $divider; border-radius: 8px; }
QGroupBox { background: $panel; border: 1px solid $divider; border-radius: 8px; margin-top: 9px; padding-top: 8px; }
QGroupBox::title { subcontrol-origin: margin; color: $text; left: 9px; padding: 0 5px; font-weight: 600; }

QPushButton {
    background: $button; color: $text; border: 1px solid $border;
    border-radius: 8px; padding: 6px 10px; min-height: 16px;
}
QPushButton:hover { background: $hover; }
QPushButton:pressed { background: $pressed; }
QPushButton:checked { background: $active; border-color: $active; color: $active_text; }
QPushButton:disabled { color: $disabled; background: $panel; border-color: $divider; }
QPushButton#primary, QPushButton#measureAction { background: $primary_fill; color: $accent_text; border-color: $accent; font-weight: 700; }
QPushButton#primary:hover, QPushButton#measureAction:hover { background: $accent_hover; border-color: $accent_hover; }
QPushButton#primary:disabled, QPushButton#measureAction:disabled { background: $panel; color: $disabled; border-color: $divider; }
QPushButton#viewSegment, QPushButton#auditionMode, QPushButton#workflowStep, QPushButton#utilityButton {
    background: transparent; border-color: transparent; padding: 6px 8px;
}
QPushButton#workflowStep { text-align: center; font-size: 14px; }
QPushButton#viewSegment:hover, QPushButton#auditionMode:hover, QPushButton#workflowStep:hover, QPushButton#utilityButton:hover {
    background: $hover;
}
QPushButton#viewSegment:checked, QPushButton#auditionMode:checked, QPushButton#workflowStep:checked, QPushButton#utilityButton:checked {
    background: $active; border-color: $active_border; color: $active_text; font-weight: 600;
}
QPushButton#workflowStep[recommended="true"] { color: $active_text; }
QPushButton#auditionMode:disabled { color: $disabled; background: transparent; border-color: transparent; }
QPushButton[disclosure="true"] { text-align: left; }
QPushButton#quickAdjust { padding-right: 24px; }
QPushButton:focus, QPushButton#primary:focus, QPushButton#measureAction:focus, QPushButton#viewSegment:focus,
QPushButton#workflowStep:focus, QPushButton#auditionMode:focus, QPushButton#utilityButton:focus { border-color: $accent; }
QPushButton#primary:focus, QPushButton#measureAction:focus { border-color: $text; }

QComboBox, QSpinBox, QDoubleSpinBox, QLineEdit {
    background: $field; border: 1px solid $border; border-radius: 8px; padding: 5px 8px;
    selection-background-color: $active; selection-color: $active_text;
}
QComboBox:hover, QSpinBox:hover, QDoubleSpinBox:hover { border-color: $handle; }
QComboBox:focus, QSpinBox:focus, QDoubleSpinBox:focus, QLineEdit:focus { border-color: $accent; }
QDoubleSpinBox { padding-left: 5px; padding-right: 22px; }
QDoubleSpinBox::up-button, QDoubleSpinBox::down-button { subcontrol-origin: padding; width: 21px; }
QComboBox::drop-down { subcontrol-origin: padding; width: 21px; border: none; background: transparent; }
QComboBox QAbstractItemView, QMenu {
    background: $field; color: $text; border: 1px solid $border;
    selection-background-color: $active; selection-color: $active_text;
}
QMenu::item { padding: 5px 22px 5px 10px; }
QMenu::item:selected { background: $active; color: $active_text; }
QMenu::item:disabled { color: $disabled; }
QDoubleSpinBox[tuningEdited="true"], QComboBox[tuningEdited="true"] { border-color: $warning; }
QSlider[tuningEdited="true"]::handle:horizontal { background: $warning; }

QTabWidget::pane { background: transparent; border: none; }
QTabWidget#analysisNavigation::tab-bar { left: 14px; }
QTabBar::tab { background: transparent; color: $muted; border: 1px solid transparent;
    border-radius: 8px; margin: 3px 1px; padding: 6px 9px; }
QTabBar::tab:hover { background: $hover; color: $text; }
QTabBar::tab:selected { background: $active; border-color: $active_border; color: $active_text; font-weight: 600; }
QTabBar::tab:focus { border-color: $accent; }

QSplitter#panelSplitter::handle:horizontal {
    background: qlineargradient(x1:0, y1:0, x2:1, y2:0, stop:0 transparent, stop:0.4 transparent,
        stop:0.41 $divider, stop:0.59 $divider, stop:0.60 transparent, stop:1 transparent);
}
QSplitter#panelSplitter::handle:vertical {
    background: qlineargradient(x1:0, y1:0, x2:0, y2:1, stop:0 transparent, stop:0.4 transparent,
        stop:0.41 $divider, stop:0.59 $divider, stop:0.60 transparent, stop:1 transparent);
}
QSplitter#panelSplitter::handle:hover, QSplitter#panelSplitter::handle:pressed { background: $active; }
QSlider { background: transparent; }
QSlider::groove:horizontal, QSlider::add-page:horizontal { height: 4px; background: $border; border-radius: 2px; }
QSlider::sub-page:horizontal { background: $accent; border-radius: 2px; }
QSlider::handle:horizontal { width: 14px; height: 14px; margin: -6px 0; border: 1px solid $handle;
    border-radius: 8px; background: $switch_knob; }
QSlider::handle:horizontal:hover, QSlider::handle:horizontal:focus { background: $accent; border-color: $accent; }
QSlider::handle:horizontal:disabled { background: $disabled; }
QProgressBar { background: $panel; color: $text; border: 1px solid $border; border-radius: 7px; text-align: center; min-height: 15px; }
QProgressBar::chunk { background: $active; border-radius: 6px; }
QTableWidget { background: $field; alternate-background-color: $panel; selection-background-color: $active;
    selection-color: $active_text; border: 1px solid $divider; border-radius: 7px; gridline-color: $divider; }
QHeaderView::section { background: $panel; color: $text; border: none; border-bottom: 1px solid $divider; padding: 5px 6px; }
QPlainTextEdit, QTextBrowser { background: $field; border: 1px solid $divider; border-radius: 8px; padding: 8px; }
QPlainTextEdit { font-family: Consolas; }
QScrollBar:vertical { background: transparent; width: 8px; margin: 0; }
QScrollBar::handle:vertical { background: $handle; border-radius: 4px; min-height: 30px; }
QScrollBar::add-line:vertical, QScrollBar::sub-line:vertical { height: 0; }
QScrollBar::add-page:vertical, QScrollBar::sub-page:vertical { background: transparent; }
QScrollBar:horizontal { background: transparent; height: 8px; margin: 0; }
QScrollBar::handle:horizontal { background: $handle; border-radius: 4px; min-width: 30px; }
QScrollBar::add-line:horizontal, QScrollBar::sub-line:horizontal { width: 0; }
QScrollBar::add-page:horizontal, QScrollBar::sub-page:horizontal { background: transparent; }
QCheckBox { spacing: 7px; background: transparent; }
QCheckBox#preferenceSwitch::indicator { width: 34px; height: 20px; border: none; background: transparent; }
QToolTip { background: $panel; color: $text; border: 1px solid $border; padding: 6px; }
""")


def current_colors():
    app = QApplication.instance()
    return THEMES.get(app.property("autoEqTheme") if app else None, THEMES[DEFAULT_THEME])


def apply_theme(app, name):
    colors = THEMES[name]
    app.setProperty("autoEqTheme", name)
    set_scheme = getattr(app.styleHints(), "setColorScheme", None)
    if set_scheme is not None:
        set_scheme(Qt.ColorScheme.Dark if name == "dark" else Qt.ColorScheme.Light)
    palette = app.palette()
    roles = {
        QPalette.Window: "window", QPalette.WindowText: "text", QPalette.Base: "field",
        QPalette.Text: "text", QPalette.Button: "button", QPalette.ButtonText: "text",
        QPalette.AlternateBase: "panel", QPalette.Highlight: "active",
        QPalette.HighlightedText: "active_text", QPalette.PlaceholderText: "muted",
    }
    for role, token in roles.items():
        palette.setColor(role, QColor(colors[token]))
    for role in (QPalette.WindowText, QPalette.Text, QPalette.ButtonText):
        palette.setColor(QPalette.Disabled, role, QColor(colors["disabled"]))
    app.setPalette(palette)
    app.setStyleSheet(_STYLE.substitute(colors))


def apply_window_theme(window, name):
    """Match Windows frame decoration to the current application theme."""
    app = QApplication.instance()
    if sys.platform != "win32" or app.platformName() != "windows":
        return
    import ctypes
    from ctypes import wintypes

    try:
        set_attribute = ctypes.windll.dwmapi.DwmSetWindowAttribute
        set_attribute.argtypes = (wintypes.HWND, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD)
        set_attribute.restype = wintypes.LONG
        hwnd = int(window.winId())
        if hasattr(Qt, "ExpandedClientAreaHint") and window.windowFlags() & Qt.ExpandedClientAreaHint:
            # Windows 11 draws a separate one-pixel frame over the expanded
            # client area. Suppress it in dark mode and restore it in light mode.
            border = wintypes.DWORD(0xFFFFFFFE if name == "dark" else 0xFFFFFFFF)
            set_attribute(hwnd, 34, ctypes.byref(border), ctypes.sizeof(border))  # DWMWA_BORDER_COLOR
        if hasattr(app.styleHints(), "setColorScheme"):
            return
        dark = wintypes.BOOL(name == "dark")
        # Older Windows 10 builds used 19 for this attribute.
        if set_attribute(hwnd, 20, ctypes.byref(dark), ctypes.sizeof(dark)) != 0:
            set_attribute(hwnd, 19, ctypes.byref(dark), ctypes.sizeof(dark))
    except (AttributeError, OSError):
        pass
