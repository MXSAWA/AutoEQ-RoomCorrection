"""主窗口：设备选择、测量、校正、实时频谱、试听与系统 EQ 应用。"""

from __future__ import annotations

import ctypes
import datetime
from contextlib import ExitStack
from ctypes import wintypes
from dataclasses import replace
import json
import os
from pathlib import Path

import numpy as np
import soundfile as sf
from PySide6.QtCore import QEvent, QPoint, Qt, QTimer, QUrl, QSettings, QSignalBlocker
from PySide6.QtGui import QDesktopServices
from PySide6.QtWidgets import (
    QAbstractButton,
    QApplication,
    QBoxLayout,
    QComboBox,
    QDialog,
    QDialogButtonBox,
    QFileDialog,
    QFrame,
    QGridLayout,
    QGroupBox,
    QHeaderView,
    QHBoxLayout,
    QLabel,
    QMainWindow,
    QMessageBox,
    QPlainTextEdit,
    QProgressBar,
    QScrollArea,
    QSizePolicy,
    QPushButton,
    QSlider,
    QSplitter,
    QTableWidget,
    QTableWidgetItem,
    QTabBar,
    QTabWidget,
    QTextBrowser,
    QVBoxLayout,
    QWidget,
)

from . import __version__, APP_NAME, apo, audio, demo, dsp, tuning, review, experience, projects, preferences
from .theme import DEFAULT_THEME, THEMES, apply_theme, apply_window_theme, current_colors
from . import curve_editor, acoustics, lab
from .time_domain import TimeDomainPanel
from .mobile import MobileController
from .update_panel import UpdatePanel
from .widgets import (
    ActionGrid, AuditionWaveform, CorrectionPlot, QuickAdjustButton, ResponseOverview, ResponsePlot, RtaPlot, SelectBox,
    StepSpinBox, StereoPositionPad, ToggleSwitch,
)
from .window_controls import WindowControls, resize_hit, fit_work_area
from .workers import (
    ApplyWorker,
    HelperSetupWorker,
    MeasurementWorker,
    PlayWorker,
    PrepareWorker,
)

APO_DOWNLOAD = "https://sourceforge.net/projects/equalizerapo/files/"

MEASUREMENT_POINTS = (
    ("主听位", "把麦克风放在平时坐着听音时头部中央的位置。"),
    ("左侧测点", "从主听位向左移约 15–25 cm。"),
    ("右侧测点", "从主听位向右移约 15–25 cm。"),
    ("左侧外测点", "从主听位向左移约 30–45 cm。"),
    ("右侧外测点", "从主听位向右移约 30–45 cm。"),
)


def _segmented_track(compact=False):
    frame = QFrame()
    frame.setObjectName("segmentedTrack")
    frame.setProperty("compact", compact)
    layout = QHBoxLayout(frame)
    layout.setContentsMargins(4, 4, 4, 4)
    layout.setSpacing(3)
    return frame, layout


class WorkspaceHeading(QFrame):
    def resizeEvent(self, event):
        direction = QBoxLayout.LeftToRight if event.size().width() >= 650 else QBoxLayout.TopToBottom
        self.layout().setDirection(direction)
        super().resizeEvent(event)


class WorkspaceHeader(QFrame):
    def event(self, event):
        if event.type() in (QEvent.Resize, QEvent.LayoutRequest):
            layout = self.layout()
            if layout is not None:
                margins = layout.contentsMargins()
                required = margins.left() + margins.right() + layout.spacing()
                required += sum(layout.itemAt(i).sizeHint().width() for i in range(layout.count()))
                direction = QBoxLayout.LeftToRight if self.width() >= required else QBoxLayout.TopToBottom
                if layout.direction() != direction:
                    layout.setDirection(direction)
        return super().event(event)


class MainWindow(QMainWindow):
    def __init__(self, settings=None):
        super().__init__()
        self._settings = settings if settings is not None else QSettings("RoomEQ", "RoomEQ")
        theme = str(self._settings.value("ui/theme", DEFAULT_THEME))
        self._theme = theme if theme in THEMES else DEFAULT_THEME
        app = QApplication.instance()
        if app.property("autoEqTheme") != self._theme:
            apply_theme(app, self._theme)
        self.setWindowTitle(f"{APP_NAME} 房间声学校正 v{__version__}")
        self.resize(1280, 820)
        self.setMinimumSize(920, 560)
        self._integrated_title_bar = self._extend_title_bar()

        self.measurement = None
        self.ref_data = None
        self._response_snapshot = None
        self._selected_response_key = 0
        self._response_order = []
        self.verify_curve = None
        self.measure_worker = None
        self._restore_eq = None
        self._measure_pending = False
        self._active_measurement = None
        self._last_level_setup = None
        self._alignment_output = None
        self._level_check_passed = False
        self.current_eq = None
        self._verify_eq = None
        self.rta_stream = None
        self.rta_peak = None
        self.play_worker = None
        self.prepare_worker = None
        self._play_cache = {}
        self._prepare_token = 0
        self._reviewed_preview = None
        self._next_work_action = None
        self.mic_calibration = None
        self.measure_points = []
        self._repeat_measurement = None
        self._position_traces = ()
        self._room_filters = []
        self._spectral_filters = []
        self._disabled_room_filters = set()
        self._manual_filters = []
        self._target_nodes = ()
        self._fir_mode = "standard"
        self._blind_comparison = False
        self._blind_result = None
        self._disabled_manual_filters = set()
        self._locked_room_gain = None
        self._auto_plan = None
        self._auto_source = None
        self._room_fit_cache = None
        self._spectral_fit_cache = None
        self._tuning_hints = {}
        self._seeking = False
        self.audition_source = None
        self.apply_worker = None
        self.setup_worker = None
        self._apo_state = {}
        self._eq_busy = False
        self._measuring = False
        self._close_waiting_for_update = False
        self._out_specs = []
        self._in_specs = []

        self._position_only_update = False
        self._stereo_position_edited = False
        self._update_timer = QTimer(self)
        self._update_timer.setSingleShot(True)
        self._update_timer.setInterval(120)
        self._update_timer.timeout.connect(self._recompute_pending)
        self._system_spatial_timer = QTimer(self)
        self._system_spatial_timer.setSingleShot(True)
        self._system_spatial_timer.setInterval(90)
        self._system_spatial_timer.timeout.connect(self._apply_system_spatial)

        self.rta_timer = QTimer(self)
        self.rta_timer.setInterval(80)
        self.rta_timer.timeout.connect(self._rta_tick)

        self.play_timer = QTimer(self)
        self.play_timer.setInterval(200)
        self.play_timer.timeout.connect(self._tick_playback)

        self.mobile = MobileController(self, MEASUREMENT_POINTS)
        self._build_ui()
        self._update_help_style()
        self._refresh_devices()
        self._update_apo_status()
        if saved := self._apo_state.get("eq"):
            _, _, position = tuning.split_spatial_position(saved["text"], saved["preamp"])
            if any(position):
                self.stereo_pad.set_position(*position)
                self.chk_spatial_experiment.setChecked(True)
                self._system_spatial_timer.stop()
        self._recompute()
        self.statusBar().showMessage("就绪 · 选择音箱和麦克风后，可以开始测量。")

    # ---------------------------------------------------------------- UI 构建

    def _extend_title_bar(self):
        if QApplication.platformName() != "windows":
            return False
        # Give the header a single owner. ExpandedClientAreaHint can create a
        # second Qt caption window which reappears after a native frame repaint.
        self.setWindowFlag(Qt.FramelessWindowHint, True)
        self._integrated_title_bar = True
        hwnd = wintypes.HWND(int(self.winId()))
        user32 = ctypes.windll.user32
        # Retain native resize, snap, system menu and min/max commands without WS_CAPTION.
        style = user32.GetWindowLongW(hwnd, -16)
        user32.SetWindowLongW(hwnd, -16, (style & ~0x00C00000) | 0x000F0000)
        user32.SetWindowPos(hwnd, None, 0, 0, 0, 0, 0x0037)  # FRAMECHANGED, no move/resize/activate/z-order
        return True

    def _build_ui(self):
        central = QWidget()
        shell = QVBoxLayout(central)
        shell.setSpacing(5)
        header = QFrame()
        header.setObjectName("header")
        self._workspace_header = header
        header_row = QHBoxLayout(header)
        header_row.setSpacing(12)
        header_content = WorkspaceHeader()
        header_content.setObjectName("headerContent")
        header_layout = QBoxLayout(QBoxLayout.LeftToRight, header_content)
        header_layout.setContentsMargins(0, 0, 0, 0)
        header_row.addWidget(header_content, 1)
        shell.addWidget(header)
        if self._integrated_title_bar:
            header_row.setContentsMargins(26, 8, 14, 8)
            shell.setContentsMargins(0, 0, 0, 0)
            body = QVBoxLayout()
            body.setContentsMargins(18, 0, 18, 0)
            body.setSpacing(5)
            shell.addLayout(body, 1)
            shell = body
        else:
            shell.setContentsMargins(18, 0, 18, 0)
            header_row.setContentsMargins(8, 13, 4, 13)
        header_layout.setSpacing(7)
        navigation = QHBoxLayout()
        navigation.setSpacing(7)
        navigation.setAlignment(Qt.AlignLeft)
        header_layout.addLayout(navigation)
        header_actions = QHBoxLayout()
        header_actions.setSpacing(7)
        header_actions.addStretch()
        header_layout.addLayout(header_actions, 1)
        icon = QApplication.windowIcon()
        if not icon.isNull():
            mark = QLabel()
            mark.setPixmap(icon.pixmap(32, 32))
            navigation.addWidget(mark, 0, Qt.AlignmentFlag.AlignVCenter)
        title = QLabel(APP_NAME)
        title.setObjectName("appTitle")
        navigation.addWidget(title)
        self.workspace_nav = QTabBar()
        self.workspace_nav.setObjectName("workspaceNav")
        self.workspace_nav.setAccessibleName("工作区导航")
        self.workspace_nav.setUsesScrollButtons(False)
        self.workspace_nav.setElideMode(Qt.ElideNone)
        self.workspace_nav.setSizePolicy(QSizePolicy.Minimum, QSizePolicy.Fixed)
        self.workspace_nav.setExpanding(False)
        self.workspace_nav.setDrawBase(False)
        navigation.addWidget(self.workspace_nav)
        self.btn_settings = QPushButton("设置")
        self.btn_settings.setObjectName("utilityButton")
        self.btn_settings.setCheckable(True)
        self.btn_settings.setAccessibleName("显示设置侧栏")
        self.btn_settings.setToolTip("音频接口、测量、校正参数和系统接入")
        self.btn_settings.toggled.connect(self._set_settings_panel)
        header_actions.addWidget(self.btn_settings)
        self.btn_theme = QPushButton("深色" if self._theme == "light" else "浅色")
        self.btn_theme.setObjectName("utilityButton")
        self.btn_theme.setAccessibleName("切换深浅主题")
        self.btn_theme.clicked.connect(self._toggle_theme)
        header_actions.addWidget(self.btn_theme)
        self.btn_updates = QPushButton("软件更新")
        self.btn_updates.setObjectName("utilityButton")
        self.btn_updates.clicked.connect(self.show_updates)
        header_actions.addWidget(self.btn_updates)
        self.eq_badge = QLabel("系统 EQ · 检测中")
        self.eq_badge.setObjectName("eqBadge")
        header_actions.addWidget(self.eq_badge, 0, Qt.AlignmentFlag.AlignVCenter)
        self.measure_strip = QFrame()
        self.measure_strip.setObjectName("measureStrip")
        strip_layout = QHBoxLayout(self.measure_strip)
        strip_layout.setContentsMargins(12, 5, 7, 5)
        self.lbl_sweep_phase = QLabel()
        self.lbl_sweep_phase.setObjectName("sectionTitle")
        self.lbl_sweep_phase.setWordWrap(True)
        self.lbl_sweep_phase.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        strip_layout.addWidget(self.lbl_sweep_phase, 1)
        self.work_progress = QProgressBar()
        self.work_progress.setFixedWidth(127)
        strip_layout.addWidget(self.work_progress)
        self.btn_work_cancel = QPushButton("取消测量")
        self.btn_work_cancel.clicked.connect(self._cancel_measure)
        strip_layout.addWidget(self.btn_work_cancel)
        self.measure_strip.hide()
        shell.addWidget(self.measure_strip)
        self.panel_splitter = QSplitter(Qt.Horizontal)
        self.panel_splitter.setObjectName("panelSplitter")
        self.panel_splitter.setChildrenCollapsible(False)
        self.panel_splitter.setHandleWidth(12)
        shell.addWidget(self.panel_splitter, 1)

        left = QFrame()
        left.setObjectName("sidebar")
        left_layout = QVBoxLayout(left)
        left_layout.setContentsMargins(0, 0, 0, 0)
        left_layout.setSpacing(9)
        self.sidebar_scroll = QScrollArea()
        self.sidebar_scroll.setObjectName("sidebarScroll")
        self.sidebar_scroll.setWidgetResizable(True)
        self.sidebar_scroll.setMinimumWidth(270)
        self.sidebar_scroll.setWidget(left)
        self.panel_splitter.addWidget(self.sidebar_scroll)

        # ---- 音频设备 ----
        box_dev = self._group("音频接口", grid=True)
        left_layout.addWidget(box_dev)
        grid = box_dev.layout()
        self.cb_out = SelectBox()
        self.cb_in = SelectBox()
        for combo in (self.cb_out, self.cb_in):
            combo.setMinimumWidth(0)
            combo.setSizeAdjustPolicy(QComboBox.AdjustToMinimumContentsLengthWithIcon)
            combo.setMinimumContentsLength(10)
            combo.currentIndexChanged.connect(lambda _, cb=combo: cb.setToolTip(cb.currentData(Qt.ToolTipRole) or cb.currentText()))
            combo.view().setMinimumWidth(440)
        self.cb_out.currentIndexChanged.connect(lambda _: self._remember_device("output"))
        self.cb_in.currentIndexChanged.connect(lambda _: self._remember_device("input"))
        self.btn_refresh = QPushButton("刷新设备列表")
        self.btn_refresh.clicked.connect(self._refresh_devices)
        grid.addWidget(self.btn_refresh, 0, 0)
        self.chk_all_devices = ToggleSwitch("显示全部音频接口（高级）")
        self.chk_all_devices.setToolTip("精简模式保留麦克风的 MME 兼容接口；全部模式还会显示 DirectSound 等接口。")
        self.chk_all_devices.toggled.connect(self._refresh_devices)
        grid.addWidget(self.chk_all_devices, 1, 0)
        self.lbl_device_count = QLabel("")
        self.lbl_device_count.setObjectName("hint")
        self.lbl_device_count.setWordWrap(True)
        grid.addWidget(self.lbl_device_count, 2, 0)

        self.sidebar_sections = {}
        self.sidebar_buttons = {}
        sidebar_track, sidebar_nav = _segmented_track(compact=True)
        left_layout.addWidget(sidebar_track)
        for key, label in (("measure", "测量设置"), ("tuning", "校正参数"), ("system", "系统接入")):
            button = QPushButton(label)
            button.setObjectName("viewSegment")
            button.setCheckable(True)
            button.clicked.connect(lambda _, section=key: self._show_sidebar(section))
            sidebar_nav.addWidget(button, 1)
            self.sidebar_buttons[key] = button
            section = QWidget()
            section_layout = QVBoxLayout(section)
            section_layout.setContentsMargins(0, 0, 0, 0)
            section_layout.setSpacing(8)
            self.sidebar_sections[key] = section
            left_layout.addWidget(section)
        measure_sidebar = self.sidebar_sections["measure"].layout()
        tuning_sidebar = self.sidebar_sections["tuning"].layout()
        system_sidebar = self.sidebar_sections["system"].layout()

        # ---- 测量 ----
        self.btn_sweep_options = QPushButton("扫频设置  ＋")
        self.btn_sweep_options.setCheckable(True)
        self.btn_sweep_options.setProperty("disclosure", True)
        box_meas = self._group("扫频设置")
        box_meas.hide()
        self.btn_sweep_options.toggled.connect(box_meas.setVisible)
        self.btn_sweep_options.toggled.connect(
            lambda opened: self.btn_sweep_options.setText("扫频设置  −" if opened else "扫频设置  ＋")
        )
        mg = box_meas.layout()
        row = QHBoxLayout()
        row.addWidget(QLabel("扫频时长"))
        self.spin_duration = StepSpinBox()
        self.spin_duration.setRange(3.0, 30.0)
        self.spin_duration.setValue(10.0)
        self.spin_duration.setDecimals(1)
        self.spin_duration.setSuffix(" 秒")
        self.spin_duration.valueChanged.connect(self._schedule_update)
        row.addWidget(self.spin_duration)
        mg.addLayout(row)

        mg.addWidget(QLabel("频率范围（Hz）"))
        row = QHBoxLayout()
        self.spin_f0 = StepSpinBox()
        self.spin_f0.setRange(10.0, 200.0)
        self.spin_f0.setValue(20.0)
        self.spin_f0.setDecimals(0)
        self.spin_f0.setAccessibleName("扫频起始频率（Hz）")
        self.spin_f0.valueChanged.connect(self._schedule_update)
        self.spin_f1 = StepSpinBox()
        self.spin_f1.setRange(1000.0, 20000.0)
        self.spin_f1.setValue(20000.0)
        self.spin_f1.setDecimals(0)
        self.spin_f1.setAccessibleName("扫频结束频率（Hz）")
        self.spin_f1.valueChanged.connect(self._schedule_update)
        row.addWidget(self.spin_f0, 1)
        row.addWidget(QLabel("–"))
        row.addWidget(self.spin_f1, 1)
        mg.addLayout(row)

        row = QHBoxLayout()
        row.addWidget(QLabel("扫频电平"))
        self.slider_level = QSlider(Qt.Horizontal)
        self.slider_level.setRange(5, 100)
        self.slider_level.setValue(60)
        self.slider_level.setToolTip("只控制测试信号。第一次测量请先降低音箱的实际音量。")
        self.lbl_level = QLabel("60%")
        self.lbl_level.setMinimumWidth(40)
        self.slider_level.valueChanged.connect(self._on_level_changed)
        row.addWidget(self.slider_level, 1)
        row.addWidget(self.lbl_level)
        mg.addLayout(row)

        self.chk_stereo_measure = ToggleSwitch("依次测量左、右声道")
        self.chk_stereo_measure.setChecked(True)
        self.chk_stereo_measure.setToolTip("立体声输出会分两次扫频，避免左右音箱同时播放造成的抵消。单声道设备只测一次。")
        self.chk_stereo_measure.toggled.connect(self._refresh_apo_ui)
        mg.addWidget(self.chk_stereo_measure)

        self.lbl_meas_status = QLabel("")
        self.lbl_meas_status.setObjectName("hint")
        self.lbl_meas_status.setWordWrap(True)
        self.lbl_meas_status.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        self.lbl_meas_status.setText("主听位和后续测点请使用相同的扫频设置。")
        self.btn_repeat_main = QPushButton("检查主听位重复性")
        self.btn_repeat_main.clicked.connect(lambda: self._start_measure(repeat_primary=True))

        target_box = self._group("目标参数", grid=True)
        self.btn_target_options = self._disclosure_button("目标曲线", target_box)
        tuning_sidebar.addWidget(self.btn_target_options)
        tuning_sidebar.addWidget(target_box)
        tg = target_box.layout()
        self.spin_tilt, self.spin_bass, self.spin_bass_fc, self.spin_treble_start = self._numeric_controls(tg, (
            ("目标斜率", -1.5, 1.5, tuning.DEFAULT_TARGET_TILT, 0.1, " dB/oct",
             "以 1 kHz 为参考。负值让曲线从低频向高频下降。"),
            ("低频目标偏移", 0, 6, 0, 0.1, " dB",
             "在估算的实测低频基线上增加目标电平。调整结果可在 EQ 增益图查看。"),
            ("低频架转折", 60, 300, 150, 5, " Hz", "控制低频目标偏移从哪个频段开始过渡。"),
            ("高频下降起点", 1000, 6000, tuning.DEFAULT_TREBLE_START, 100, " Hz",
             "1 kHz 到该频率之间保留平缓目标，之后按目标斜率下降。"),
        ))
        for control in (self.spin_bass_fc, self.spin_treble_start):
            control.setDecimals(0)
        self.cb_bass_target = SelectBox()
        self.cb_bass_target.setAccessibleName("低频目标预设")
        for label, offset in (("自定义", None), ("保留实测低频", 0.0), ("低频微抬", 1.5)):
            self.cb_bass_target.addItem(label, offset)
        self.cb_bass_target.setCurrentIndex(1)
        self.cb_bass_target.currentIndexChanged.connect(self._apply_bass_target_preset)
        self.spin_bass.valueChanged.connect(self._sync_bass_target_preset)
        tg.addWidget(QLabel("低频目标预设"), 4, 0)
        tg.addWidget(self.cb_bass_target, 4, 1)
        self.chk_lock_target = ToggleSwitch("智能调音沿用当前目标")
        self.chk_lock_target.setToolTip("沿用当前目标曲线。仍可直接手动调整目标参数。")
        self.chk_lock_target.toggled.connect(self._lock_target)
        tg.addWidget(self.chk_lock_target, 5, 0, 1, 2)

        plan_box = self._group("调音方案")
        tuning_sidebar.insertWidget(0, plan_box)
        pg = plan_box.layout()
        self.lbl_sidebar_plan = QLabel()
        self.lbl_sidebar_plan.setObjectName("hint")
        self.lbl_sidebar_plan.setWordWrap(True)
        self.lbl_sidebar_plan.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        pg.addWidget(self.lbl_sidebar_plan)
        self.lbl_sidebar_targets = QLabel()
        self.lbl_sidebar_targets.setObjectName("hint")
        self.lbl_sidebar_targets.setWordWrap(True)
        pg.addWidget(self.lbl_sidebar_targets)
        self.btn_restore_suggestion = QPushButton("恢复智能建议")
        self.btn_restore_suggestion.clicked.connect(self._restore_suggestion)
        self.btn_restore_suggestion.hide()
        pg.addWidget(self.btn_restore_suggestion)
        self.lbl_bass_outcome = QLabel()
        self.lbl_bass_outcome.setObjectName("hint")
        self.lbl_bass_outcome.setWordWrap(True)
        self.lbl_bass_outcome.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)

        self.btn_advanced = QPushButton("房间校正  ＋")
        self.btn_advanced.setCheckable(True)
        self.btn_advanced.setProperty("disclosure", True)
        tuning_sidebar.addWidget(self.btn_advanced)
        box_eq = self._group("校正频段与增益")
        tuning_sidebar.addWidget(box_eq)
        box_eq.hide()
        self.btn_advanced.toggled.connect(box_eq.setVisible)
        self.btn_advanced.toggled.connect(self._update_tuning_panel)
        eg = box_eq.layout()
        limits = QGridLayout()
        eg.addLayout(limits)
        (self.spin_low_limit, self.spin_high_limit, self.spin_maxcut,
         self.spin_maxboost, self.spin_filter_count) = self._numeric_controls(limits, (
            ("校正起点", 20, 200, 40, 5, " Hz",
             "限制滤波器中心频率的搜索起点。滤波器在此频率外会逐渐归零。"),
            ("校正终点", 100, 500, 300, 10, " Hz",
             "限制滤波器中心频率的搜索终点。有效范围还受扫频和校准频带限制。"),
            ("单段最大衰减", -8, 0, -5, 0.1, " dB",
             "允许单段房间滤波器达到的最大衰减，填 0 dB 则禁用衰减。"),
            ("单段最大提升", 0, tuning.room_boost_limit(False), 0, 0.1, " dB",
             "设置房间校正的单段增益上限。填 0 dB 则禁用房间正增益。"),
            ("最多滤波段数", 0, 8, 5, 1, "", "自动房间 PEQ 的段数上限。填 0 则关闭房间滤波。"),
        ))
        for control in (self.spin_low_limit, self.spin_high_limit, self.spin_filter_count):
            control.setDecimals(0)
        self.spin_low_limit.valueChanged.connect(lambda value: self.spin_high_limit.setMinimum(max(100, value * 2)))
        strength_row = QHBoxLayout()
        strength_row.addWidget(QLabel("滤波增益比例"))
        self.slider_strength = QSlider(Qt.Horizontal)
        self.slider_strength.setAccessibleName("滤波增益比例")
        self.slider_strength.setRange(0, 100)
        self.slider_strength.setToolTip("按比例缩放每段房间滤波器的 dB 值。例如建议 −5 dB，60% 时为 −3 dB。")
        self.lbl_strength = QLabel("0%")
        self.slider_strength.valueChanged.connect(lambda value: (self.lbl_strength.setText(f"{value}%"), self._schedule_update()))
        strength_row.addWidget(self.slider_strength, 1)
        strength_row.addWidget(self.lbl_strength)
        eg.addLayout(strength_row)
        row = QHBoxLayout()
        row.addWidget(QLabel("平滑度"))
        self.cb_smooth = SelectBox()
        self.cb_smooth.setAccessibleName("测量平滑")
        for text, val in (("1/3 倍频程", 3), ("1/6 倍频程", 6), ("1/12 倍频程", 12)):
            self.cb_smooth.addItem(text, val)
        self.cb_smooth.setCurrentIndex(1)
        self.cb_smooth.currentIndexChanged.connect(self._schedule_update)
        row.addWidget(self.cb_smooth)
        eg.addLayout(row)

        mic_row = QHBoxLayout()
        self.btn_mic_cal = QPushButton("导入麦克风校准")
        self.btn_mic_cal.clicked.connect(self._load_mic_calibration)
        self.btn_clear_mic_cal = QPushButton("清除")
        self.btn_clear_mic_cal.clicked.connect(self._clear_mic_calibration)
        mic_row.addWidget(self.btn_mic_cal)
        mic_row.addWidget(self.btn_clear_mic_cal)
        cal_box = self._group("麦克风校准")
        cal_box.layout().addLayout(mic_row)
        self.lbl_mic_cal = QLabel("可导入与当前麦克风和朝向匹配的校准文件。")
        self.lbl_mic_cal.setObjectName("hint")
        self.lbl_mic_cal.setWordWrap(True)
        self.lbl_mic_cal.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        cal_box.layout().addWidget(self.lbl_mic_cal)

        self.btn_tone_options = QPushButton("全频 EQ  ＋")
        self.btn_tone_options.setCheckable(True)
        self.btn_tone_options.setProperty("disclosure", True)
        tuning_sidebar.addWidget(self.btn_tone_options)
        tone_box = self._group("回放增益", grid=True)
        tuning_sidebar.addWidget(tone_box)
        tone_box.hide()
        self.btn_tone_options.toggled.connect(tone_box.setVisible)
        self.btn_tone_options.toggled.connect(self._update_tuning_panel)
        wg = tone_box.layout()
        (self.spin_tone_low, self.spin_presence, self.spin_tone_high,
         self.spin_spectral_strength) = self._numeric_controls(wg, (
            ("低频增益", -6, 6, 0, 0.1, " dB",
             "宽带低频回放增益。提升会在保护频率及实测低频截止附近逐渐退出。"),
            ("存在感", -3, 3, 0, 0.1, " dB", "以 2.3 kHz 为中心宽带调整，人声和乐器都会受影响。"),
            ("高频增益", -6, 3, 0, 0.1, " dB", "宽带高频回放增益，主要影响约 6.5 kHz 以上。"),
            ("中高频校正比例", 0, 100, 0, 5, "%",
             "缩放全频智能调音生成的中高频滤波器。设为 0% 可单独旁路这部分。"),
        ))
        self.spin_spectral_strength.setDecimals(0)
        self.lbl_auto_upper = QLabel()
        self.lbl_auto_upper.setObjectName("hint")
        self.lbl_auto_upper.setWordWrap(True)
        wg.addWidget(self.lbl_auto_upper, 4, 0, 1, 2)
        self.cb_points = SelectBox()
        self.cb_points.setAccessibleName("宽带 EQ 采样点数")
        for points in (31, 61, 121):
            self.cb_points.addItem(f"{points} 点", points)
        self.cb_points.setCurrentIndex(1)
        self.cb_points.currentIndexChanged.connect(self._schedule_update)
        wg.addWidget(QLabel("曲线采样"), 5, 0)
        wg.addWidget(self.cb_points, 5, 1)

        measure_sidebar.addWidget(self.btn_sweep_options)
        measure_sidebar.addWidget(box_meas)
        measure_sidebar.addWidget(cal_box)
        measure_sidebar.addWidget(self.lbl_meas_status)

        # ---- 系统 EQ ----
        box_apo = self._group("系统 EQ")
        system_sidebar.addWidget(box_apo)
        ag = box_apo.layout()
        self.lbl_apo = QLabel("检测中…")
        self.lbl_apo.setObjectName("hint")
        self.lbl_apo.setWordWrap(True)
        self.lbl_apo.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        ag.addWidget(self.lbl_apo)

        row = QHBoxLayout()
        self.btn_setup = QPushButton("授权系统接入")
        self.btn_setup.setToolTip(
            "首次授权创建独立 EQ 配置；之后更新配置自动加载，不再运行计划任务或重启音频服务。"
        )
        self.btn_setup.clicked.connect(self._setup_helper)
        self.btn_recheck = QPushButton("刷新接入状态")
        self.btn_recheck.clicked.connect(self._recheck_apo)
        row.addWidget(self.btn_setup)
        row.addWidget(self.btn_recheck)
        ag.addLayout(row)

        self.btn_install = QPushButton("获取 Equalizer APO")
        self.btn_install.clicked.connect(self._install_apo)
        ag.addWidget(self.btn_install)
        self.btn_selector = QPushButton("挂载输出设备")
        self.btn_selector.clicked.connect(self._open_selector)
        ag.addWidget(self.btn_selector)

        self.btn_apply = QPushButton("应用到系统")
        self.btn_apply.setObjectName("primary")
        self.btn_apply.clicked.connect(self._apply_eq)
        self.btn_apply.setEnabled(False)
        self.btn_toggle = QPushButton("启用已保存 EQ")
        self.btn_toggle.setObjectName("eqToggle")
        self.btn_toggle.setMinimumWidth(105)
        self.btn_toggle.clicked.connect(self._toggle_eq)
        self.btn_toggle.setEnabled(False)
        header_actions.addWidget(self.btn_toggle)
        persistent_hint = QLabel("退出 AutoEQ 后，系统 EQ 会继续生效。要恢复原声，请点顶部「停用系统 EQ」。")
        persistent_hint.setObjectName("hint")
        persistent_hint.setWordWrap(True)
        ag.addWidget(persistent_hint)

        row = QHBoxLayout()
        self.btn_export = QPushButton("导出配置")
        self.btn_export.clicked.connect(self._export_eq)
        row.addWidget(self.btn_export)
        self.btn_config_text = QPushButton("查看配置文本")
        self.btn_config_text.clicked.connect(lambda: self.config_dialog.show())
        row.addWidget(self.btn_config_text)
        ag.addLayout(row)

        self.chk_auto_apply = ToggleSwitch("三点测量后自动调音并应用")
        self.chk_auto_apply.setChecked(False)
        self.chk_auto_apply.setToolTip("第三个有效测点完成后生成智能方案。所选输出是唯一已挂载设备且可写入时自动应用。")
        ag.addWidget(self.chk_auto_apply)
        left_layout.addStretch(1)

        # ---- 右侧标签页 ----
        self.tabs = QTabWidget()
        self.tabs.setObjectName("mainNavigation")
        self.tabs.setMinimumWidth(490)
        self.tabs.setUsesScrollButtons(True)
        self.tabs.setElideMode(Qt.ElideNone)
        self.tabs.tabBar().setObjectName("primaryTabs")
        self.tabs.tabBar().setExpanding(False)
        self.panel_splitter.addWidget(self.tabs)
        self.panel_splitter.setStretchFactor(0, 0)
        self.panel_splitter.setStretchFactor(1, 1)
        handle = self.panel_splitter.handle(1)
        handle.setToolTip("拖动调整左右区域的宽度")
        handle.setAccessibleName("左右区域分隔线")
        self.analysis_tabs = QTabWidget()
        self.analysis_tabs.setObjectName("analysisNavigation")
        self.analysis_tabs.tabBar().setObjectName("analysisTabs")
        self.analysis_tabs.tabBar().setExpanding(False)
        self.tabs.addTab(self.analysis_tabs, "分析")

        self.response_scroll = QScrollArea()
        self.response_scroll.setWidgetResizable(True)
        self.response_scroll.setFrameShape(QFrame.NoFrame)
        response_body = QWidget()
        response_body.setObjectName("workspaceBody")
        self.response_scroll.setWidget(response_body)
        resp_layout = QVBoxLayout(response_body)
        resp_layout.setContentsMargins(14, 12, 14, 12)
        source_bar = QHBoxLayout()
        source_label = QLabel("实测曲线")
        self.cb_response_point = SelectBox()
        self.cb_response_point.setAccessibleName("频响测点")
        self.cb_response_point.setSizeAdjustPolicy(QComboBox.AdjustToMinimumContentsLengthWithIcon)
        self.cb_response_point.setMinimumContentsLength(10)
        source_label.setBuddy(self.cb_response_point)
        self.cb_response_point.currentIndexChanged.connect(self._select_response_point)
        source_bar.addWidget(source_label)
        source_bar.addWidget(self.cb_response_point, 1)
        self.btn_archive = QPushButton("保存快照")
        self.btn_archive.clicked.connect(lambda: experience.save_snapshot(self))
        source_bar.addWidget(self.btn_archive)
        self.btn_compare = QPushButton("打开快照对比")
        self.btn_compare.clicked.connect(lambda: experience.compare(self))
        source_bar.addWidget(self.btn_compare)
        resp_layout.addLayout(source_bar)
        resp_bar = QHBoxLayout()
        self.btn_save_ref = QPushButton("保留实测参考")
        self.btn_save_ref.clicked.connect(self._save_ref)
        self.btn_clear_ref = QPushButton("清除参考")
        self.btn_clear_ref.clicked.connect(self._clear_ref)
        self.lbl_ref = QLabel("")
        self.lbl_ref.setObjectName("hint")
        self.lbl_ref.setWordWrap(True)
        resp_bar.addWidget(self.btn_save_ref)
        resp_bar.addWidget(self.btn_clear_ref)
        resp_bar.addWidget(self.lbl_ref, 1)
        self.chk_plot_positions = ToggleSwitch("显示各测点")
        self.chk_plot_positions.setToolTip("显示每个听音位置的平滑频响。")
        self.chk_plot_positions.setEnabled(False)
        self.chk_plot_positions.toggled.connect(self._update_position_traces)
        resp_bar.addWidget(self.chk_plot_positions)
        resp_layout.addLayout(resp_bar)
        self.response_splitter = QSplitter(Qt.Vertical)
        self.response_splitter.setObjectName("panelSplitter")
        self.response_splitter.setHandleWidth(10)
        self.response_splitter.setChildrenCollapsible(False)
        self.response_splitter.setSizePolicy(QSizePolicy.Expanding, QSizePolicy.Ignored)
        self.lbl_response_title = QLabel("频响与目标")
        self.lbl_response_title.setObjectName("sectionTitle")
        self.plot_resp = ResponsePlot()
        self.plot_resp.setMinimumHeight(185)
        self.plot_resp.setToolTip("移动鼠标查看读数。右键可设置坐标范围或切换图例。")
        self.plot_corr = CorrectionPlot()
        correction_title = QLabel("EQ 增益")
        correction_title.setObjectName("sectionTitle")
        plot_area_minimum = self.response_splitter.handleWidth()
        for title, plot in ((self.lbl_response_title, self.plot_resp), (correction_title, self.plot_corr)):
            pane = QWidget()
            pane_layout = QVBoxLayout(pane)
            pane_layout.setContentsMargins(0, 2, 0, 2)
            pane_layout.setSpacing(3)
            pane_layout.addWidget(title)
            pane_layout.addWidget(plot, 1)
            plot_area_minimum += pane_layout.minimumSize().height()
            self.response_splitter.addWidget(pane)
        self.response_splitter.setMinimumHeight(plot_area_minimum)
        self.response_splitter.setStretchFactor(0, 3)
        self.response_splitter.setStretchFactor(1, 2)
        self.response_splitter.setSizes([330, 214])
        handle = self.response_splitter.handle(1)
        handle.setToolTip("拖动分隔线，调整上下图表高度")
        handle.setAccessibleName("频响与 EQ 增益图分隔线")
        self._syncing_plot_x = False
        for source, destination in ((self.plot_resp, self.plot_corr), (self.plot_corr, self.plot_resp)):
            source.getViewBox().sigXRangeChanged.connect(
                lambda _, bounds, target=destination: self._sync_plot_frequency(target, bounds)
            )
        resp_layout.addWidget(self.response_splitter, 1)
        self.lbl_eq_summary = QLabel()
        self.lbl_eq_summary.setObjectName("hint")
        self.lbl_eq_summary.setWordWrap(True)
        resp_layout.addWidget(self.lbl_eq_summary)
        self.btn_filter_details = QPushButton("滤波器明细  ＋")
        self.btn_filter_details.setCheckable(True)
        self.btn_filter_details.setProperty("disclosure", True)
        resp_layout.addWidget(self.btn_filter_details)
        self.room_filter_table = QTableWidget(0, 6)
        self.room_filter_table.setHorizontalHeaderLabels(("启用", "频率 Hz", "建议 dB", "当前 dB", "Q 值", "声道"))
        self.room_filter_table.horizontalHeader().setSectionResizeMode(QHeaderView.Stretch)
        self.room_filter_table.verticalHeader().setVisible(False)
        self.room_filter_table.verticalHeader().setDefaultSectionSize(28)
        self.room_filter_table.setAlternatingRowColors(True)
        self.room_filter_table.setShowGrid(False)
        self.room_filter_table.hide()
        self.room_filter_table.itemChanged.connect(self._change_room_filter)
        self.btn_filter_details.toggled.connect(self._show_filter_details)
        self.btn_filter_details.toggled.connect(self._scroll_to_filter_details)
        resp_layout.addWidget(self.room_filter_table)
        manual_row = QHBoxLayout()
        self.btn_add_manual = QPushButton("添加手动 PEQ")
        self.btn_add_manual.clicked.connect(lambda: self._edit_manual_filter())
        manual_row.addWidget(self.btn_add_manual)
        self.btn_edit_manual = QPushButton("编辑选中手动段")
        self.btn_edit_manual.clicked.connect(lambda: self._edit_manual_filter(self._selected_manual_filter()))
        manual_row.addWidget(self.btn_edit_manual)
        self.btn_remove_manual = QPushButton("删除选中手动段")
        self.btn_remove_manual.clicked.connect(self._remove_manual_filter)
        manual_row.addWidget(self.btn_remove_manual)
        manual_row.addStretch(1)
        self.room_filter_table.itemSelectionChanged.connect(self._refresh_manual_actions)
        resp_layout.addLayout(manual_row)
        self.analysis_tabs.addTab(self.response_scroll, "响应与校正")

        self.time_domain = TimeDomainPanel()
        self.time_domain.back_button.clicked.connect(lambda: self._show_analysis(self.response_scroll))
        self.analysis_tabs.addTab(self.time_domain, "时域分析")

        tab_rta = QWidget()
        rta_layout = QVBoxLayout(tab_rta)
        rta_layout.setContentsMargins(14, 12, 14, 12)
        rta_bar = QHBoxLayout()
        self.btn_rta = QPushButton("开始监测")
        self.btn_rta.setObjectName("measureAction")
        self.btn_rta.clicked.connect(self._toggle_rta)
        self.chk_peak = ToggleSwitch("峰值保持")
        self.chk_peak.toggled.connect(self._on_peak_toggled)
        self.lbl_rta_level = QLabel("电平 -- dBFS")
        self.lbl_rta_level.setMinimumWidth(120)
        rta_bar.addWidget(self.btn_rta)
        rta_bar.addWidget(self.chk_peak)
        rta_bar.addStretch(1)
        rta_bar.addWidget(self.lbl_rta_level)
        rta_layout.addLayout(rta_bar)
        self.plot_rta = RtaPlot()
        rta_layout.addWidget(self.plot_rta, 1)
        self.analysis_tabs.addTab(tab_rta, "实时频谱")

        audition_page = QWidget()
        ab_layout = QVBoxLayout(audition_page)
        ab_layout.setContentsMargins(0, 0, 0, 0)
        ab_layout.setSpacing(9)
        player_card = QFrame()
        player_card.setObjectName("workspaceHero")
        player_card_layout = QVBoxLayout(player_card)
        player_card_layout.setContentsMargins(14, 12, 14, 12)
        player_card_layout.setSpacing(10)
        player_layout = QVBoxLayout()
        player_layout.setSpacing(10)
        player_card_layout.addLayout(player_layout, 1)
        row = QHBoxLayout()
        self.btn_open_audio = QPushButton("打开音频文件")
        self.btn_open_audio.setObjectName("measureAction")
        self.btn_open_audio.clicked.connect(self._open_audio)
        row.addWidget(self.btn_open_audio)
        self.lbl_file = QLabel("未载入音频")
        self.lbl_file.setObjectName("sectionTitle")
        self.lbl_file.setWordWrap(True)
        self.lbl_file.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        row.addWidget(self.lbl_file, 1)
        player_card_layout.insertLayout(0, row)

        row = QHBoxLayout()
        row.addWidget(QLabel("测试信号"))
        self.cb_signal = SelectBox()
        self.cb_signal.setSizeAdjustPolicy(QComboBox.AdjustToMinimumContentsLengthWithIcon)
        self.cb_signal.setMinimumContentsLength(5)
        for text, val in (
            ("白噪声", "white"),
            ("粉红噪声", "pink"),
            ("对数扫频", "sweep"),
            ("正弦波", "sine"),
        ):
            self.cb_signal.addItem(text, val)
        row.addWidget(self.cb_signal, 1)
        self.spin_sine = StepSpinBox()
        self.spin_sine.setRange(20.0, 20000.0)
        self.spin_sine.setValue(1000.0)
        self.spin_sine.setSuffix(" Hz")
        self.spin_sine.setToolTip("正弦波频率")
        self.spin_sine.setVisible(False)
        self.cb_signal.currentIndexChanged.connect(
            lambda: self.spin_sine.setVisible(self.cb_signal.currentData() == "sine")
        )
        self.btn_load_signal = QPushButton("载入信号")
        self.btn_load_signal.clicked.connect(self._load_test_signal)
        row.addWidget(self.btn_load_signal)
        player_layout.addLayout(row)
        player_layout.addWidget(self.spin_sine, 0, Qt.AlignLeft)

        self.audition_waveform = AuditionWaveform()
        self.audition_waveform.setMinimumHeight(78)
        player_layout.addWidget(self.audition_waveform, 1)

        row = QHBoxLayout()
        self.slider_pos = QSlider(Qt.Horizontal)
        self.slider_pos.setRange(0, 1000)
        self.slider_pos.setToolTip("拖动可定位播放位置")
        self.slider_pos.sliderPressed.connect(self._on_seek_start)
        self.slider_pos.sliderReleased.connect(self._on_seek_end)
        self.slider_pos.valueChanged.connect(self._show_playback_position)
        self.slider_pos.actionTriggered.connect(self._on_seek_action)
        self.lbl_time = QLabel("00:00 / 00:00")
        self.lbl_time.setMinimumWidth(110)
        row.addWidget(self.slider_pos, 1)
        row.addWidget(self.lbl_time)
        player_layout.addLayout(row)

        row = QHBoxLayout()
        self.btn_play_a = QPushButton("A 原声")
        self.btn_play_a.setToolTip("播放未经过 AutoEQ 滤波的音频，并与 B 匹配平均电平。")
        self.btn_play_a.setCheckable(True)
        self.btn_play_a.setMinimumHeight(47)
        self.btn_play_a.clicked.connect(lambda: self._play(False))
        self.btn_play_room = QPushButton("仅低频校正")
        self.btn_play_room.setCheckable(True)
        self.btn_play_room.clicked.connect(lambda: self._play("room"))
        self.btn_play_room.setToolTip("只试听低频房间 PEQ。B 还会加入中高频校正和其他调整。")
        self.btn_play_room.setMinimumHeight(47)
        self.btn_play_b = QPushButton("B 完整方案")
        self.btn_play_b.setCheckable(True)
        self.btn_play_b.setMinimumHeight(47)
        self.btn_play_b.clicked.connect(lambda: self._play(True))
        self.btn_stop = QPushButton("停止")
        self.btn_stop.clicked.connect(self._stop_play)
        self.chk_loop = ToggleSwitch("循环")
        self.btn_play_a.setEnabled(False)
        self.btn_play_room.setEnabled(False)
        self.btn_play_b.setEnabled(False)
        self.btn_stop.setEnabled(False)
        modes_track, modes = _segmented_track()
        for button in (self.btn_play_a, self.btn_play_room, self.btn_play_b):
            button.setObjectName("auditionMode")
            modes.addWidget(button, 1)
        row.addWidget(modes_track, 1)
        row.addWidget(self.btn_stop)
        row.addWidget(self.chk_loop)
        player_card_layout.insertLayout(1, row)
        ab_layout.addWidget(player_card, 1)
        self.btn_audition_bypass_system = QPushButton("旁路 AutoEQ 系统 EQ")
        self.btn_audition_bypass_system.clicked.connect(self._bypass_audition_system_eq)
        self.btn_audition_bypass_system.hide()
        self.lbl_audition_hint = QLabel(
            "三种试听可在同一播放位置切换。音乐匹配响度，测试信号匹配 RMS。"
        )
        self.lbl_audition_hint.setObjectName("hint")
        self.lbl_audition_hint.setWordWrap(True)
        self.lbl_audition_hint.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        audition_status = QHBoxLayout()
        audition_status.addWidget(self.lbl_audition_hint, 1)
        self.btn_blind = QPushButton("偏好盲听")
        self.btn_blind.clicked.connect(lambda: experience.listen(self))
        audition_status.addWidget(self.btn_blind)
        audition_status.addWidget(self.btn_audition_bypass_system)
        ab_layout.insertLayout(0, audition_status)
        self.btn_finish_audition = QPushButton("前往应用与复测")
        self.btn_finish_audition.setObjectName("primary")
        self.btn_finish_audition.clicked.connect(lambda: self._open_workbench_stage("apply"))
        ab_layout.addWidget(self.btn_finish_audition, 0, Qt.AlignRight)

        self.config_dialog = QDialog(self)
        self.config_dialog.setWindowTitle("Equalizer APO 配置")
        self.config_dialog.setAttribute(Qt.WA_QuitOnClose, False)
        self.config_dialog.resize(590, 360)
        tab_text = self.config_dialog
        text_layout = QVBoxLayout(tab_text)
        text_layout.setContentsMargins(14, 12, 14, 12)
        row = QHBoxLayout()
        self.btn_copy = QPushButton("复制配置文本")
        self.btn_copy.clicked.connect(self._copy_eq)
        self.lbl_preamp = QLabel("")
        self.lbl_preamp.setObjectName("hint")
        row.addWidget(self.btn_copy)
        row.addWidget(self.lbl_preamp)
        row.addStretch(1)
        text_layout.addLayout(row)
        self.txt_eq = QPlainTextEdit()
        self.txt_eq.setReadOnly(True)
        self.txt_eq.setPlaceholderText("设置宽带 EQ 或完成有效测量后，这里会显示预览的 Equalizer APO 配置。")
        text_layout.addWidget(self.txt_eq, 1)

        tab_help = QWidget()
        self.help_page = tab_help
        help_layout = QVBoxLayout(tab_help)
        help_layout.setContentsMargins(14, 12, 14, 12)
        self.help_browser = QTextBrowser()
        self.help_browser.setOpenExternalLinks(True)
        help_layout.addWidget(self.help_browser)
        self.tabs.addTab(tab_help, "使用说明")
        self.update_panel = UpdatePanel(self._settings)
        self.update_dialog = QDialog(self)
        self.update_dialog.setWindowTitle("软件更新")
        self.update_dialog.setAttribute(Qt.WA_QuitOnClose, False)
        self.update_dialog.setMinimumWidth(480)
        update_layout = QVBoxLayout(self.update_dialog)
        update_layout.setContentsMargins(0, 0, 0, 0)
        update_layout.addWidget(self.update_panel)
        self.update_panel.release_found.connect(self._show_update_indicator)
        self.update_panel.install_requested.connect(self._request_update_install)
        self.update_panel.worker_idle.connect(self._close_after_update_cancel)
        self._build_settings_dock(shell)
        self._build_tuning_workspace(audition_page)
        for index in range(self.tabs.count()):
            self.workspace_nav.addTab("工作台" if index == 0 else self.tabs.tabText(index))
        self.workspace_nav.currentChanged.connect(self.tabs.setCurrentIndex)
        self.tabs.tabBar().hide()
        self.tabs.currentChanged.connect(self._update_workspace_context)
        self.analysis_tabs.currentChanged.connect(self._refresh_time_domain)
        for tabs in (self.tabs, self.analysis_tabs):
            for index in range(tabs.count()):
                tabs.widget(index).setProperty("workspacePage", True)

        if self._integrated_title_bar:
            header_row.addWidget(WindowControls(self), 0, Qt.AlignTop)
        self.setCentralWidget(central)
        try:
            self._sidebar_width = int(self._settings.value("ui/sidebar_width", 326))
        except (TypeError, ValueError, OverflowError):
            self._sidebar_width = 326
        self.sidebar_scroll.hide()
        self.panel_splitter.splitterMoved.connect(self._save_sidebar_width)
        for button in self.findChildren(QPushButton):
            button.setCursor(Qt.PointingHandCursor)

    def _build_settings_dock(self, shell):
        self.settings_dock = QFrame()
        self.settings_dock.setObjectName("settingsDock")
        dock = QHBoxLayout(self.settings_dock)
        dock.setContentsMargins(6, 14, 6, 10)
        dock.setSpacing(12)
        devices = QGridLayout()
        devices.setHorizontalSpacing(8)
        devices.setVerticalSpacing(7)
        for row, (name, control) in enumerate((("音箱", self.cb_out), ("麦克风", self.cb_in))):
            label = QLabel(name)
            label.setBuddy(control)
            control.setAccessibleName(name)
            devices.addWidget(label, row, 0)
            if control is self.cb_out:
                devices.addWidget(control, row, 1, 1, 2)
            else:
                devices.addWidget(control, row, 1)
        self.lbl_mobile = QLabel()
        self.lbl_mobile.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        self.lbl_mobile.hide()
        devices.addWidget(self.lbl_mobile, 1, 1)
        self.btn_mobile = QPushButton("连接手机")
        self.btn_mobile.setToolTip("通过同一局域网使用手机麦克风测量，并控制电脑试听。")
        self.btn_mobile.clicked.connect(self.mobile.toggle)
        devices.addWidget(self.btn_mobile, 1, 2)
        devices.setColumnStretch(1, 1)
        dock.addLayout(devices, 4)

        self.plan_dock = QWidget()
        self.plan_dock.setObjectName("planDock")
        self.plan_dock_layout = QHBoxLayout(self.plan_dock)
        self.plan_dock_layout.setContentsMargins(0, 0, 0, 0)
        self.plan_dock_layout.setSpacing(12)
        self.btn_dock_room = QuickAdjustButton()
        self.btn_dock_tone = QuickAdjustButton()
        for button, key in ((self.btn_dock_room, "room"), (self.btn_dock_tone, "tone")):
            button.clicked.connect(lambda _, adjustment=key: self._open_quick_adjustment(adjustment))
        self.plan_dock_layout.addWidget(self._dock_divider())
        controls = QVBoxLayout()
        controls.setSpacing(7)
        controls.addWidget(self.btn_dock_room)
        controls.addWidget(self.btn_dock_tone)
        self.btn_profile = QPushButton("听感档案")
        self.btn_profile.clicked.connect(lambda: preferences.dialog(self))
        self.btn_profile.setObjectName("utilityButton")
        self.lbl_smart_tone = QLabel()
        self.lbl_smart_tone.setObjectName("hint")
        self.lbl_smart_tone.setWordWrap(True)
        self.lbl_smart_tone.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        controls.addWidget(self.lbl_smart_tone)
        self.btn_smart_reset = QPushButton("恢复智能建议")
        self.btn_smart_reset.clicked.connect(self._restore_suggestion)
        controls.addWidget(self.btn_smart_reset)
        self.plan_dock_layout.addLayout(controls, 3)
        self.plan_dock_layout.addWidget(self._dock_divider())
        dock.addWidget(self.plan_dock, 9)
        dock.addStretch(5)
        self._dock_layout = dock
        self.plan_dock.hide()
        shell.addWidget(self.settings_dock)

    @staticmethod
    def _dock_divider():
        divider = QFrame()
        divider.setObjectName("dockDivider")
        return divider

    def _set_settings_panel(self, visible):
        self.sidebar_scroll.setVisible(visible)
        if visible:
            total = self.panel_splitter.width() - self.panel_splitter.handleWidth()
            width = max(self.sidebar_scroll.minimumWidth(), min(self._sidebar_width, total - self.tabs.minimumWidth()))
            self.panel_splitter.setSizes([width, total - width])

    def _save_sidebar_width(self, *_):
        width = self.panel_splitter.sizes()[0]
        if width:
            self._sidebar_width = width
            self._settings.setValue("ui/sidebar_width", width)

    def _open_settings(self, section):
        self._show_sidebar(section)
        self.btn_settings.setChecked(True)

    def _open_quick_adjustment(self, key):
        self._open_settings("tuning")
        button = self.btn_advanced if key == "room" else self.btn_tone_options
        button.setChecked(True)
        button.setFocus()
        first = self.spin_low_limit if key == "room" else self.spin_tone_low
        self.sidebar_scroll.ensureWidgetVisible(first, 0, 72)

    def _toggle_theme(self):
        self._theme = "dark" if self._theme == "light" else "light"
        apply_theme(QApplication.instance(), self._theme)
        if self.isVisible():
            apply_window_theme(self, self._theme)
        self._settings.setValue("ui/theme", self._theme)
        self.btn_theme.setText("浅色" if self._theme == "dark" else "深色")
        colors = current_colors()
        for panel in (self.plot_resp, self.plot_corr, self.plot_rta, self.time_domain):
            panel.apply_theme(colors)
        self._refresh_plan_legend()
        self._update_help_style()

    def _update_help_style(self):
        browser = self.help_browser
        scroll = browser.verticalScrollBar()
        offset = scroll.value()
        colors = current_colors()
        browser.document().setDefaultStyleSheet(
            f"a {{ color: {colors['active_text']}; }} h2 {{ margin-top: 20px; }}"
        )
        browser.setMarkdown(Path(__file__).with_name("guide.md").read_text(encoding="utf-8"))
        browser.document().setDocumentMargin(12)
        scroll.setValue(offset)

    @staticmethod
    def _disclosure_button(label, content):
        button = QPushButton(f"{label}  ＋")
        button.setCheckable(True)
        button.setProperty("disclosure", True)
        content.hide()
        button.toggled.connect(content.setVisible)
        button.toggled.connect(lambda opened: button.setText(f"{label}  {'−' if opened else '＋'}"))
        return button

    def _show_sidebar(self, section):
        for key, widget in self.sidebar_sections.items():
            widget.setVisible(key == section)
            self.sidebar_buttons[key].setChecked(key == section)
        self.sidebar_scroll.verticalScrollBar().setValue(0)

    def _update_workspace_context(self):
        page = self.tabs.currentWidget()
        with QSignalBlocker(self.workspace_nav):
            self.workspace_nav.setCurrentIndex(self.tabs.currentIndex())
        if page is self.workbench_scroll:
            self._show_sidebar(self._workbench_sidebar_section)
        elif page is not self.help_page:
            self._show_sidebar("tuning")
        self._update_settings_dock()
        self._refresh_time_domain()

    def _update_settings_dock(self):
        page = self.tabs.currentWidget()
        plan = page is self.workbench_scroll and self._workbench_stage == "plan"
        self.plan_dock.setVisible(plan)
        self._dock_layout.setStretch(self._dock_layout.count() - 1, 0 if plan else 6)
        self.settings_dock.setVisible(page is not self.help_page)
        self._set_dock_padding(plan)

    def _set_dock_padding(self, plan):
        extra = max(0, min(60, self.height() - 640)) if plan else 0
        self._dock_layout.setContentsMargins(6, 14 + extra // 3, 6, 10 + 2 * extra // 3)

    def showEvent(self, event):
        apply_window_theme(self, self._theme)
        super().showEvent(event)

    def nativeEvent(self, event_type, message):
        header = getattr(self, "_workspace_header", None)
        if event_type == b"windows_generic_MSG" and getattr(self, "_integrated_title_bar", False):
            msg = wintypes.MSG.from_address(int(message))
            hwnd = wintypes.HWND(msg.hWnd)
            if msg.message == 0x0083 and msg.lParam:  # WM_NCCALCSIZE
                if ctypes.windll.user32.IsZoomed(hwnd) and not self.isFullScreen():
                    fit_work_area(hwnd, msg.lParam)
                return True, 0
            if msg.message == 0x0084 and header is not None and self.isVisible():  # WM_NCHITTEST
                point = wintypes.POINT(ctypes.c_short(msg.lParam & 0xffff).value,
                                       ctypes.c_short((msg.lParam >> 16) & 0xffff).value)
                if ctypes.windll.user32.ScreenToClient(hwnd, ctypes.byref(point)):
                    scale = self.devicePixelRatioF()
                    pos = QPoint(int(point.x / scale), int(point.y / scale))
                    if not self.isMaximized() and not self.isFullScreen():
                        edge = resize_hit(pos, self.size())
                        if edge:
                            return True, edge
                    local = header.mapFrom(self, pos)
                    if header.rect().contains(local):
                        child = header.childAt(local)
                        while child and child is not header:
                            if isinstance(child, (QAbstractButton, QTabBar)) or child is self.eq_badge:
                                return True, 1  # HTCLIENT
                            child = child.parentWidget()
                        return True, 2  # HTCAPTION
        return super().nativeEvent(event_type, message)

    def resizeEvent(self, event):
        super().resizeEvent(event)
        if hasattr(self, "plan_dock"):
            self._set_dock_padding(not self.plan_dock.isHidden())

    def _show_analysis(self, page):
        self.analysis_tabs.setCurrentWidget(page)
        self.tabs.setCurrentWidget(self.analysis_tabs)

    def _build_tuning_workspace(self, audition_page):
        workbench = QWidget()
        workbench.setObjectName("workspaceBody")
        layout = QVBoxLayout(workbench)
        layout.setContentsMargins(2, 9, 2, 6)
        layout.setSpacing(8)

        self.workbench_scroll = QScrollArea()
        self.workbench_scroll.setWidgetResizable(True)
        self.workbench_scroll.viewport().setProperty("workspacePage", True)
        self.workbench_scroll.setWidget(workbench)
        self.workflow_steps = {}
        self.workflow_pages = {}
        heading = WorkspaceHeading()
        heading.setObjectName("workflowHeading")
        heading_layout = QBoxLayout(QBoxLayout.TopToBottom, heading)
        heading_layout.setContentsMargins(5, 10, 4, 13)
        heading_layout.setSpacing(6)
        self.workbench_title = QLabel()
        self.workbench_title.setObjectName("workspaceTitle")
        heading_layout.addWidget(self.workbench_title, 1)
        steps = QHBoxLayout()
        steps.setSpacing(4)
        for stage, name in (("measure", "1  测量"), ("plan", "2  方案"), ("audition", "3  试听"),
                            ("apply", "4  应用与复测"), ("spatial", "声像实验")):
            button = QPushButton(name)
            button.setObjectName("workflowStep")
            button.setCheckable(True)
            button.clicked.connect(lambda _, step=stage: self._open_workbench_stage(step))
            self.workflow_steps[stage] = button
            steps.addWidget(button)
            if stage in ("measure", "plan", "audition"):
                rule = QFrame()
                rule.setObjectName("sectionRule")
                rule.setFixedHeight(1)
                steps.addWidget(rule, 1, Qt.AlignVCenter)
        self.workflow_steps["spatial"].setToolTip("调整系统播放和完整方案 B 的声像")
        heading_layout.addLayout(steps, 3)
        layout.addWidget(heading)
        heading_rule = QFrame()
        heading_rule.setObjectName("sectionRule")
        heading_rule.setFixedHeight(1)
        layout.addWidget(heading_rule)
        tools = QHBoxLayout()
        self.chk_guide = QPushButton("智能")
        self.btn_pro = QPushButton("专业")
        for button in (self.chk_guide, self.btn_pro):
            button.setCheckable(True)
            button.setObjectName("workflowStep")
            tools.addWidget(button)
        self.chk_guide.setToolTip("主听位测完自动生成方案，收起高级参数。")
        self.btn_pro.setToolTip("自行选择测点、调整校正参数和查看诊断。")
        self.btn_pro.clicked.connect(self._choose_professional)
        self.chk_guide.setChecked(self._settings.value("guide", "0") == "1")
        self.chk_guide.clicked.connect(lambda: self.chk_guide.setChecked(True))
        self.lbl_mode = QLabel()
        self.lbl_mode.setObjectName("hint")
        self.lbl_mode.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        self.lbl_mode.setWordWrap(True)
        tools.addWidget(self.lbl_mode, 1)
        self.btn_lab = QPushButton("声学实验室")
        self.btn_lab.setObjectName("utilityButton")
        self.btn_lab.clicked.connect(lambda: lab.open_lab(self))
        tools.addWidget(self.btn_lab)
        tools.addWidget(self.btn_profile)
        self.btn_load_project = QPushButton("打开工程")
        self.btn_save_project = QPushButton("保存工程")
        self.btn_load_project.clicked.connect(lambda: projects.choose(self))
        self.btn_save_project.clicked.connect(lambda: projects.save_dialog(self))
        for button in (self.btn_load_project, self.btn_save_project):
            button.setObjectName("utilityButton")
            tools.addWidget(button)
        layout.addLayout(tools)

        next_card = QFrame()
        self.work_next_card = next_card
        next_card.setObjectName("workspaceHero")
        next_row = QHBoxLayout(next_card)
        self._work_next_home = next_row
        next_row.setContentsMargins(12, 9, 12, 9)
        self.lbl_work_next = QLabel()
        self.lbl_work_next.setObjectName("sectionTitle")
        self.lbl_work_next.setWordWrap(True)
        self.lbl_work_next.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        next_row.addWidget(self.lbl_work_next, 1)
        self.btn_work_next = QPushButton()
        self.btn_work_next.setObjectName("primary")
        self.btn_work_next.clicked.connect(self._run_next_work_action)
        next_row.addWidget(self.btn_work_next)
        layout.addWidget(next_card)

        for stage in ("measure", "plan", "audition", "apply", "spatial"):
            if stage == "audition":
                page = audition_page
            else:
                page = QWidget()
                page_layout = QVBoxLayout(page)
                page_layout.setContentsMargins(0, 0, 0, 0)
                page_layout.setSpacing(9)
            self.workflow_pages[stage] = page
            layout.addWidget(page, 1)
        measure_page = self.workflow_pages["measure"].layout()
        plan_page = self.workflow_pages["plan"].layout()
        apply_page = self.workflow_pages["apply"].layout()

        hero = QFrame()
        hero.setObjectName("workspaceHero")
        hero_layout = QHBoxLayout(hero)
        hero_layout.setContentsMargins(16, 12, 12, 12)
        hero_layout.setSpacing(22)
        intro = QVBoxLayout()
        intro.setSpacing(6)
        intro.addStretch()
        self.lbl_work_count = QLabel()
        self.lbl_work_count.setObjectName("sectionTitle")
        intro.addWidget(self.lbl_work_count)
        note = QLabel("面向音箱确定左右，每次以主听位为基准。")
        note.setObjectName("hint")
        note.setWordWrap(True)
        intro.addWidget(note)
        intro.addStretch()
        hero_layout.addLayout(intro, 4)

        chart = QVBoxLayout()
        chart.setSpacing(5)
        self.lbl_overview = QLabel()
        self.lbl_overview.setObjectName("hint")
        chart.addWidget(self.lbl_overview)
        self.response_overview = ResponseOverview()
        chart.addWidget(self.response_overview)
        hero_layout.addLayout(chart, 6)

        auto_panel = QFrame()
        auto_panel.setObjectName("planSurface")
        auto_layout = QVBoxLayout(auto_panel)
        auto_layout.setContentsMargins(4, 0, 4, 0)
        auto_layout.setSpacing(7)
        plan_header = QHBoxLayout()
        self.lbl_plan_legend = QLabel()
        self.lbl_plan_legend.setObjectName("planLegend")
        self.lbl_plan_legend.setWordWrap(True)
        self.lbl_plan_legend.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        plan_header.addWidget(self.lbl_plan_legend, 1)
        self.lbl_plan_phase = QLabel()
        self.lbl_plan_phase.setObjectName("planPhase")
        plan_header.addWidget(self.lbl_plan_phase)
        self.btn_auto_tune = QPushButton("一键智能调音")
        self.btn_auto_tune.setObjectName("utilityButton")
        self.btn_auto_tune.clicked.connect(lambda: self._auto_tune())
        plan_header.addWidget(self.btn_auto_tune)
        self.btn_curve = QPushButton("目标曲线")
        self.btn_graph_eq = QPushButton("图形 PEQ")
        self.btn_diagnosis = QPushButton("声学诊断")
        for button in (self.btn_curve, self.btn_graph_eq, self.btn_diagnosis):
            button.setObjectName("utilityButton")
            plan_header.addWidget(button)
        self.btn_curve.clicked.connect(lambda: curve_editor.open_editor(self, True))
        self.btn_graph_eq.clicked.connect(lambda: curve_editor.open_editor(self, False))
        self.btn_diagnosis.clicked.connect(lambda: experience.diagnosis(self))
        auto_layout.addLayout(plan_header)
        self.plan_overview = ResponseOverview(expanded=True)
        self.plan_overview.setMinimumHeight(180)
        self.plan_overview.setAccessibleName("主听位原始频响、校正预估与复测")
        auto_layout.addWidget(self.plan_overview, 1)
        self.lbl_plan_metrics = QLabel()
        self.lbl_plan_metrics.setObjectName("planMetrics")
        self.lbl_plan_metrics.setWordWrap(True)
        self.lbl_plan_metrics.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        self.plan_dock_layout.addWidget(self.lbl_plan_metrics, 4)
        self.lbl_auto_plan = QLabel()
        self.lbl_auto_plan.setObjectName("hint")
        self.lbl_auto_plan.setWordWrap(True)
        self.lbl_auto_plan.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        plan_page.addWidget(auto_panel, 1)

        measurement_status = QHBoxLayout()
        self.btn_check_level = QPushButton("检查电平")
        self.btn_check_level.setToolTip("播放短测试信号。调过 Windows 音量、音箱音量或麦克风增益后，请重新检查。")
        self.btn_check_level.clicked.connect(self._start_level_check)
        measurement_status.addWidget(self.btn_check_level, 0, Qt.AlignTop)
        captions = QVBoxLayout()
        self.lbl_work_activity = QLabel()
        self.lbl_work_activity.setObjectName("workActivity")
        self.lbl_work_activity.setWordWrap(True)
        captions.addWidget(self.lbl_work_activity)
        self.lbl_level_check_status = QLabel()
        self.lbl_level_check_status.setObjectName("levelCheckStatus")
        self.lbl_level_check_status.setWordWrap(True)
        self.lbl_level_check_status.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        self.lbl_level_check_status.hide()
        captions.addWidget(self.lbl_level_check_status)
        measurement_status.addLayout(captions, 1)
        measure_page.addLayout(measurement_status)

        self.btn_work_measure = QPushButton("测主听位")
        self.btn_work_measure.clicked.connect(self._start_measure)
        self.btn_work_measure.setToolTip("首次测量会自动检查电平。设置相同时继续正式扫频。")
        self.btn_work_add = QPushButton("添加左右测点")
        self.btn_work_add.clicked.connect(lambda: self._start_measure(extra_point=True))
        self.btn_work_demo = QPushButton("加载演示")
        self.btn_work_demo.clicked.connect(self._toggle_demo)
        self.btn_single_tune = QPushButton("仅主听位调音")
        self.btn_single_tune.clicked.connect(self._tune_main_seat)
        self.btn_work_response = QPushButton("查看左右曲线")
        self.btn_work_response.clicked.connect(lambda: self._show_analysis(self.response_scroll))
        measure_actions = QHBoxLayout()
        for button in (self.btn_work_measure, self.btn_work_add, self.btn_single_tune, self.btn_repeat_main, self.btn_work_demo):
            measure_actions.addWidget(button, 1)
        measure_page.addLayout(measure_actions)
        self.chk_guide.toggled.connect(self._change_mode)
        self.chk_guide.toggled.connect(lambda on: self._settings.setValue("guide", str(int(on))))

        points = QGridLayout()
        points.setSpacing(8)
        for column in range(6):
            points.setColumnStretch(column, 1)
        self.point_cards = []
        for index, (label, placement) in enumerate(MEASUREMENT_POINTS):
            card = QFrame()
            card.setObjectName("pointCard")
            card.setToolTip(placement)
            card_layout = QVBoxLayout(card)
            card_layout.setContentsMargins(11, 8, 11, 8)
            card_layout.setSpacing(3)
            name = QLabel(label)
            name.setObjectName("pointName")
            status = QLabel()
            status.setObjectName("pointState")
            card_layout.addWidget(name)
            card_layout.addWidget(status)
            self.point_cards.append((card, status))
            if index < 3:
                points.addWidget(card, 0, index * 2, 1, 2)
            else:
                points.addWidget(card, 1, (index - 3) * 3, 1, 3)
        measure_page.addLayout(points)
        measure_page.addWidget(hero, 1)

        filters = QFrame()
        filters.setObjectName("filterPanel")
        filter_layout = QVBoxLayout(filters)
        filter_layout.setContentsMargins(11, 9, 11, 10)
        filter_layout.setSpacing(6)
        filter_layout.addWidget(self.lbl_auto_plan)
        self.lbl_tuning_diagnostics = QLabel()
        self.lbl_tuning_diagnostics.setObjectName("hint")
        self.lbl_tuning_diagnostics.setWordWrap(True)
        filter_layout.addWidget(self.lbl_tuning_diagnostics)
        self.lbl_tuning_diagnostics.setSizePolicy(QSizePolicy.Preferred, QSizePolicy.Maximum)
        filter_layout.addWidget(self.lbl_bass_outcome)
        self.btn_try_room = QPushButton("低频校正设为 60%")
        self.btn_try_room.clicked.connect(lambda: self.slider_strength.setValue(60))
        self.btn_reset_room = QPushButton("关闭低频校正")
        self.btn_reset_room.clicked.connect(lambda: self.slider_strength.setValue(0))
        self.btn_open_audition = QPushButton("前往 A/B 试听")
        self.btn_open_audition.clicked.connect(lambda: self._open_workbench_stage("audition"))
        self.btn_work_verify = QPushButton("复测已应用 EQ")
        self.btn_work_verify.clicked.connect(self._start_verify_measure)
        filter_layout.addWidget(ActionGrid((self.btn_try_room, self.btn_reset_room)))
        self._plan_actions = QVBoxLayout()
        self._plan_actions.setSpacing(7)
        self._plan_actions.addWidget(self.btn_open_audition)
        self._plan_actions.addWidget(self.btn_work_response)
        self.plan_dock_layout.addLayout(self._plan_actions, 2)
        self.lbl_single_fit_note = QLabel()
        self.lbl_single_fit_note.setObjectName("hint")
        self.lbl_single_fit_note.setWordWrap(True)
        self.lbl_single_fit_note.hide()
        plan_page.addWidget(self.lbl_single_fit_note)
        self.btn_plan_details = self._disclosure_button("校正诊断与低频试听选项", filters)
        self.btn_plan_details.setObjectName("utilityButton")
        plan_page.addWidget(self.btn_plan_details, 0, Qt.AlignLeft)
        plan_page.addWidget(filters)
        spatial_page = self.workflow_pages["spatial"].layout()
        spatial_page.addWidget(self._build_alignment_controls())
        spatial_page.addWidget(self._build_spatial_controls())
        spatial_page.addStretch(1)

        apply_box = self._group("系统应用")
        self.lbl_work_apply_status = QLabel()
        self.lbl_work_apply_status.setObjectName("hint")
        self.lbl_work_apply_status.setWordWrap(True)
        apply_box.layout().addWidget(self.lbl_work_apply_status)
        self.btn_work_system_settings = QPushButton("查看系统 EQ 设置")
        self.btn_work_system_settings.clicked.connect(lambda: self._open_settings("system"))
        apply_actions = QHBoxLayout()
        apply_actions.addWidget(self.btn_apply, 1)
        apply_actions.addWidget(self.btn_work_system_settings, 1)
        apply_box.layout().addLayout(apply_actions)
        apply_page.addWidget(apply_box)
        verify_box = self._group("应用后复测")
        self.lbl_work_verify_status = QLabel()
        self.lbl_work_verify_status.setObjectName("hint")
        self.lbl_work_verify_status.setWordWrap(True)
        verify_box.layout().addWidget(self.lbl_work_verify_status)
        self.btn_work_verify_result = QPushButton("查看复测对照")
        self.btn_work_verify_result.clicked.connect(self._open_verification_response)
        verify_actions = QHBoxLayout()
        verify_actions.addWidget(self.btn_work_verify, 1)
        verify_actions.addWidget(self.btn_work_verify_result, 1)
        verify_box.layout().addLayout(verify_actions)
        self.btn_refine = QPushButton("闭环优化")
        self.btn_refine.clicked.connect(lambda: experience.refine(self))
        self.btn_report = QPushButton("导出复测 PDF")
        self.btn_report.clicked.connect(lambda: experience.export_pdf(self))
        verify_actions.addWidget(self.btn_refine, 1)
        verify_actions.addWidget(self.btn_report, 1)
        apply_page.addWidget(verify_box)
        apply_page.addStretch(1)

        workbench.setProperty("workspacePage", True)
        self.tabs.insertTab(0, self.workbench_scroll, "调音工作台")
        self._open_workbench_stage("measure")
        self._change_mode(self.chk_guide.isChecked())

    def _choose_professional(self):
        self.chk_guide.setChecked(False)
        self.btn_pro.setChecked(True)

    def _change_mode(self, smart):
        self.btn_pro.setChecked(not smart)
        self.btn_plan_details.setVisible(not smart)
        self.btn_curve.setVisible(not smart)
        self.btn_graph_eq.setVisible(not smart)
        if smart:
            self.btn_plan_details.setChecked(False)
            self.btn_settings.setChecked(False)
        self.chk_auto_apply.setVisible(not smart)
        self.lbl_smart_tone.setVisible(smart)
        self.btn_smart_reset.setVisible(smart)
        self.btn_dock_room.setVisible(not smart)
        self.btn_dock_tone.setVisible(not smart)
        self._mode_hint()

    def _mode_hint(self):
        tips = {
            "measure": "测完主听位自动生成方案。也可以继续测左右两点。",
            "plan": "先看校正预估，再试听。可从听感档案载入偏好。",
            "audition": "用熟悉的音乐试听。偏好盲听可以建立个人档案。",
            "apply": "确认音箱后再应用，保持原位复测实际变化。",
            "spatial": "声像实验可改变系统播放，复测前请关闭。",
        }
        self.lbl_mode.setText(tips[self._workbench_stage] if self.chk_guide.isChecked()
                              else "手动选择测点与参数，可随时一键调音。")

    def _build_alignment_controls(self):
        self.alignment_panel = panel = self._group("左右声道校准")
        layout = panel.layout()
        grid = QGridLayout()
        for column, label in enumerate(("声道", "延迟", "电平", "反相")):
            grid.addWidget(QLabel(label), 0, column)
        self.alignment_controls = []
        for row, label in enumerate(("左", "右"), 1):
            delay = StepSpinBox()
            delay.setRange(0, 60)
            delay.setDecimals(2)
            delay.setSingleStep(.05)
            delay.setSuffix(" ms")
            delay.setAccessibleName(f"{label}声道延迟")
            trim = StepSpinBox()
            trim.setRange(-12, 0)
            trim.setSingleStep(.1)
            trim.setDecimals(1)
            trim.setSuffix(" dB")
            trim.setAccessibleName(f"{label}声道电平衰减")
            flip = ToggleSwitch("")
            flip.setAccessibleName(f"{label}声道反相")
            delay.valueChanged.connect(self._manual_delay_changed)
            trim.valueChanged.connect(self._alignment_changed)
            flip.toggled.connect(self._alignment_changed)
            self.alignment_controls.append((delay, trim, flip))
            grid.addWidget(QLabel(label), row, 0)
            grid.addWidget(delay, row, 1)
            grid.addWidget(trim, row, 2)
            grid.addWidget(flip, row, 3)
        layout.addLayout(grid)
        self.chk_auto_alignment = ToggleSwitch("单点调音自动对齐左右时间")
        self.chk_auto_alignment.setChecked(True)
        layout.addWidget(self.chk_auto_alignment)
        self.lbl_alignment = QLabel()
        self.lbl_alignment.setObjectName("hint")
        self.lbl_alignment.setWordWrap(True)
        layout.addWidget(self.lbl_alignment)
        self.btn_measured_alignment = QPushButton("使用实测延迟")
        self.btn_measured_alignment.clicked.connect(lambda: self._apply_measured_alignment())
        distance = QPushButton("按距离对齐…")
        distance.clicked.connect(self._alignment_distance_dialog)
        self.btn_match_stereo_level = QPushButton("匹配左右电平")
        self.btn_match_stereo_level.clicked.connect(self._match_stereo_level)
        reset = QPushButton("重置声道校准")
        reset.clicked.connect(self._reset_alignment)
        layout.addWidget(ActionGrid((self.btn_measured_alignment, distance, self.btn_match_stereo_level, reset)))
        return panel

    def _alignment_changed(self, *_):
        self._alignment_output = self._measurement_setup()[0][0]
        self._schedule_update()

    def _manual_delay_changed(self, *_):
        self.chk_auto_alignment.setChecked(False)
        self._alignment_changed()

    def _channel_alignment(self):
        spec = self._sel_out_spec()
        if not spec or spec.get("channels", 2) < 2 or self._alignment_output != self._measurement_setup()[0][0]:
            return (0, 0), (0, 0), (1, 1)
        return (
            tuple(delay.value() for delay, _, _ in self.alignment_controls),
            tuple(trim.value() for _, trim, _ in self.alignment_controls),
            tuple(-1 if flip.isChecked() else 1 for _, _, flip in self.alignment_controls),
        )

    def _reset_alignment(self):
        for delay, trim, flip in self.alignment_controls:
            with QSignalBlocker(delay), QSignalBlocker(trim), QSignalBlocker(flip):
                delay.setValue(0)
                trim.setValue(0)
                flip.setChecked(False)
        self._alignment_output = None
        self.chk_auto_alignment.setChecked(True)
        self._schedule_update()

    def _set_channel_delays(self, right_minus_left):
        for (control, _, _), delay in zip(
            self.alignment_controls, (max(0, right_minus_left), max(0, -right_minus_left)), strict=True
        ):
            with QSignalBlocker(control):
                control.setValue(delay)
        self._alignment_output = self._measurement_setup()[0][0]

    def _alignment_measurement(self):
        point = self.measurement
        return point if point and point.get("setup") == self._measurement_setup() and point.get("channels") == 2 else {}

    def _apply_measured_alignment(self, *, refresh=True):
        difference = self._alignment_measurement().get("arrival_difference_ms")
        if difference is not None:
            self._set_channel_delays(difference if abs(difference) >= .08 else 0)
            if refresh:
                self._recompute()
        elif not refresh:
            self._set_channel_delays(0)

    def _alignment_distance_dialog(self):
        dialog = QDialog(self)
        dialog.setWindowTitle("按听音距离对齐")
        layout = QVBoxLayout(dialog)
        fields = QGridLayout()
        left, right = self._numeric_controls(fields, (
            ("左箱到主听位", 1, 2000, 100, 1, " cm", "测量从左音箱到主听位耳朵中心的距离。"),
            ("右箱到主听位", 1, 2000, 100, 1, " cm", "测量从右音箱到主听位耳朵中心的距离。"),
        ), live=False)
        layout.addLayout(fields)
        actions = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        actions.accepted.connect(dialog.accept)
        actions.rejected.connect(dialog.reject)
        layout.addWidget(actions)
        if dialog.exec():
            self.chk_auto_alignment.setChecked(False)
            self._set_channel_delays((right.value() - left.value()) * 10 / 343)
            self._recompute()

    def _match_stereo_level(self):
        point = self._alignment_measurement()
        if point.get("channel_db") is None:
            return
        low, high = max(300, point["f0"]), min(2000, point["f1"])
        if high <= low:
            return
        grid = np.geomspace(low, high, 100)
        difference = float(np.median(np.interp(grid, point["f"], point["channel_db"][0] - point["channel_db"][1])))
        for (_, trim, _), gain in zip(self.alignment_controls, (-max(0, difference), min(0, difference)), strict=True):
            with QSignalBlocker(trim):
                trim.setValue(gain)
        self._alignment_output = self._measurement_setup()[0][0]
        self._recompute()

    def _build_spatial_controls(self):
        panel = self._group("声像方向")
        layout = panel.layout()
        self.chk_spatial_experiment = ToggleSwitch("启用声像实验")
        self.chk_spatial_experiment.toggled.connect(self._update_position_effect)
        layout.addWidget(self.chk_spatial_experiment)
        self.stereo_pad = StereoPositionPad()
        self.stereo_pad.positionChanged.connect(self._on_stereo_position_changed)
        row = QHBoxLayout()
        row.addWidget(self.stereo_pad, 0, Qt.AlignTop)
        details = QVBoxLayout()
        self.lbl_stereo_position = QLabel("正前方 · 耳朵高度")
        self.lbl_stereo_position.setObjectName("sectionTitle")
        self.lbl_stereo_position.setWordWrap(True)
        details.addWidget(self.lbl_stereo_position)
        self.lbl_spatial_hint = QLabel()
        self.lbl_spatial_hint.setObjectName("hint")
        self.lbl_spatial_hint.setWordWrap(True)
        details.addWidget(self.lbl_spatial_hint)
        self.btn_center_stereo = QPushButton("回到正前方")
        self.btn_center_stereo.setEnabled(False)
        self.btn_center_stereo.clicked.connect(lambda: self.stereo_pad.set_position(0, 0))
        details.addWidget(self.btn_center_stereo)
        self.btn_spatial_system = QPushButton("启用系统实时声像")
        self.btn_spatial_system.clicked.connect(lambda: self._apply_system_spatial(enable=True))
        details.addWidget(self.btn_spatial_system)
        details.addStretch(1)
        row.addLayout(details, 1)
        layout.addLayout(row)
        self.btn_spatial_play = QPushButton("试听完整方案 B")
        self.btn_spatial_play.clicked.connect(self.btn_play_b.click)
        self.btn_spatial_stop = QPushButton("停止")
        self.btn_spatial_stop.setEnabled(False)
        self.btn_spatial_stop.clicked.connect(self._stop_play)
        source = QPushButton("前往 A/B 试听")
        source.clicked.connect(lambda: self._open_workbench_stage("audition"))
        layout.addWidget(ActionGrid((self.btn_spatial_play, self.btn_spatial_stop, source)))
        return panel

    def _open_workbench_stage(self, stage):
        finish_audition = (stage == "apply" and self.tabs.currentWidget() is self.workbench_scroll
                           and self._workbench_stage == "audition")
        if finish_audition:
            if self._update_timer.isActive():
                self._recompute_pending()
            self._stop_play()
            self._reviewed_preview = self._preview_review_key() if self._can_export() else None
        self._workbench_stage = stage
        self._mode_hint()
        self._workbench_sidebar_section = {"measure": "measure", "apply": "system"}.get(stage, "tuning")
        self.tabs.setCurrentWidget(self.workbench_scroll)
        self._show_sidebar(self._workbench_sidebar_section)
        self.workbench_title.setText({"measure": "测点与实测响应", "plan": "校正方案", "audition": "A/B 试听",
                                      "apply": "应用与复测", "spatial": "声像实验"}[stage])
        actions = self._plan_actions if stage == "plan" else self._work_next_home
        if actions.indexOf(self.btn_work_next) < 0:
            actions.insertWidget(0 if stage == "plan" else actions.count(), self.btn_work_next)
        for name, page in self.workflow_pages.items():
            page.setVisible(name == stage)
        for name, button in self.workflow_steps.items():
            button.setChecked(name == stage)
        self._update_settings_dock()
        self.workbench_scroll.verticalScrollBar().setValue(0)
        if finish_audition:
            self._refresh_apo_ui()
        else:
            self._show_workflow_actions()

    def _run_next_work_action(self):
        if self._next_work_action is not None:
            stage, button = self._next_work_action
            self._open_workbench_stage(stage)
            if button is not self.btn_open_audition:
                button.click()

    def _show_workflow_actions(self):
        stage = self._workbench_stage
        recommended = self._next_work_action[1] if self._next_work_action else None
        apply_actions = (self.btn_apply, self.btn_work_verify, self.btn_work_verify_result, self.btn_work_system_settings)
        show_card = stage == "measure" or (stage == "apply" and recommended is not None
                                           and recommended not in apply_actions)
        self.work_next_card.setVisible(show_card)
        shortcut = recommended if show_card or stage == "plan" else None
        for action in (self.btn_work_measure, self.btn_auto_tune, self.btn_open_audition, *apply_actions):
            action.setVisible(action is not shortcut)
        self.btn_work_add.setVisible(self.btn_work_add.isEnabled() and self.btn_work_add is not shortcut)
        duplicate_status = stage == "apply" and show_card and self.lbl_work_next.text() == self.lbl_work_apply_status.text()
        self.lbl_work_apply_status.setVisible(not duplicate_status)

    def _preview_review_key(self):
        if not self.current_eq or not self.current_eq.get("quality_ok", True):
            return None
        eq = self.current_eq
        return id(self.measurement), self._sel_out(), eq["text"], eq["preamp"]

    def _sync_plot_frequency(self, target, bounds):
        if self._syncing_plot_x:
            return
        self._syncing_plot_x = True
        try:
            target.setXRange(*bounds, padding=0)
        finally:
            self._syncing_plot_x = False

    @staticmethod
    def _group(title: str, grid: bool = False) -> QGroupBox:
        box = QGroupBox(title)
        layout = QGridLayout(box) if grid else QVBoxLayout(box)
        layout.setContentsMargins(10, 14, 10, 10)
        if grid:
            layout.setHorizontalSpacing(8)
            layout.setVerticalSpacing(7)
        else:
            layout.setSpacing(7)
        return box

    def _numeric_controls(self, layout, fields, *, live=True):
        controls = []
        for row, (name, minimum, maximum, default, step, suffix, hint) in enumerate(fields):
            control = StepSpinBox()
            control.setDecimals(1)
            control.setRange(minimum, maximum)
            control.setSingleStep(step)
            control.setValue(default)
            control.setSuffix(suffix)
            control.setAccessibleName(name)
            control.setToolTip(hint)
            if live:
                control.valueChanged.connect(self._schedule_update)
            label = QLabel(name)
            label.setBuddy(control)
            layout.addWidget(label, row, 0)
            layout.addWidget(control, row, 1)
            controls.append(control)
        layout.setColumnStretch(1, 1)
        return controls

    # ---------------------------------------------------------------- 设备

    def _saved_device(self, kind):
        try:
            spec = json.loads(self._settings.value(f"devices/{kind}", "null"))
            return spec if isinstance(spec, dict) else None
        except (ValueError, TypeError):
            return None

    def _remember_device(self, kind):
        spec = self._sel_out_spec() if kind == "output" else self._sel_in_spec()
        if spec:
            self._settings.setValue(f"devices/{kind}", json.dumps(spec, ensure_ascii=False))
            if kind == "output":
                self._stop_play()
                if self._alignment_output is not None and self._alignment_output != self._measurement_setup()[0][0]:
                    self._reset_alignment()
            else:
                self._stop_rta()
                if self.mic_calibration and self.mic_calibration.get("device_name") != spec["name"]:
                    self._clear_mic_calibration()
                    self.statusBar().showMessage("麦克风已改变，请为当前麦克风重新导入匹配的校准文件。", 8000)
            self._clear_verification()
            self._refresh_apo_ui()

    def _refresh_devices(self):
        previous = {"output": self._sel_out_spec() or self._saved_device("output"), "input": self._sel_in_spec() or self._saved_device("input")}
        try:
            devices, hostapis = audio.list_devices()
            default_out, default_in = audio.default_pair()
        except Exception as exc:
            self.lbl_meas_status.setText(f"无法枚举音频设备：{exc}")
            devices, hostapis = [], []
            default_out = default_in = None
        with QSignalBlocker(self.cb_out), QSignalBlocker(self.cb_in):
            self.cb_out.clear()
            self.cb_in.clear()
            show_all = self.chk_all_devices.isChecked()
            self._out_specs = audio.device_choices(devices, hostapis, "output", show_all)
            self._in_specs = audio.device_choices(devices, hostapis, "input", show_all)
            for kind, combo, specs, default in (
                ("output", self.cb_out, self._out_specs, default_out),
                ("input", self.cb_in, self._in_specs, default_in),
            ):
                prev = previous[kind]
                for spec in specs:
                    label = spec["name"] if not show_all else f"[{spec['hostapi']}] {spec['name']}"
                    if kind == "input" and not show_all:
                        label = ("[兼容 MME] " if "mme" in spec["hostapi"].casefold() else "[WASAPI] " if "wasapi" in spec["hostapi"].casefold() else f"[{spec['hostapi']}] ") + label
                    if sum(other["name"] == spec["name"] and other["hostapi"] == spec["hostapi"] for other in specs) > 1 and not show_all:
                        label += f" · 端点 {spec['index']}"
                    if spec["index"] == default:
                        label += " · 系统默认"
                    combo.addItem(label, spec["index"])
                    combo.setItemData(combo.count() - 1, f"{spec['name']}\n{spec['hostapi']}", Qt.ToolTipRole)
                exact = [i for i, spec in enumerate(specs) if prev and spec["name"] == prev["name"] and spec["hostapi"] == prev["hostapi"]]
                restored = next((i for i in exact if specs[i]["index"] == prev.get("index")), -1)
                if restored < 0 and len(exact) == 1:
                    restored = exact[0]
                if restored < 0:
                    same_name = [i for i, spec in enumerate(specs) if prev and spec["name"] == prev["name"]]
                    if len(same_name) == 1:
                        restored = same_name[0]
                if restored < 0 and default is not None:
                    restored = combo.findData(default)
                if restored >= 0:
                    combo.setCurrentIndex(restored)
                combo.setToolTip(combo.currentData(Qt.ToolTipRole) or "未发现可用设备")
            self.lbl_device_count.setText(f"{len(self._out_specs)} 个输出 · {len(self._in_specs)} 个输入选项" + (" · 全部接口" if show_all else " · 精简列表"))
            self.cb_in.setToolTip((self.cb_in.currentData(Qt.ToolTipRole) or "") + "\n若 WASAPI 不可用，请选择同一麦克风的 [兼容 MME] 项。")
            ok = self.cb_out.count() > 0 and (self.cb_in.count() > 0 or self.mobile.spec is not None)
            if not ok:
                self.lbl_meas_status.setText("请检查音箱输出，选择本地麦克风或点底部「连接手机」。")
            self._refresh_apo_ui()

    def _sel_out(self):
        return self.cb_out.currentData()

    def _sel_in(self):
        return self.cb_in.currentData()

    def _sel_out_spec(self):
        row = self.cb_out.currentIndex()
        if 0 <= row < len(self._out_specs):
            return dict(self._out_specs[row])
        return None

    def _sel_in_spec(self):
        row = self.cb_in.currentIndex()
        if 0 <= row < len(self._in_specs):
            return dict(self._in_specs[row])
        return None

    # ---------------------------------------------------------------- 测量

    def _set_measuring(self, active: bool):
        self._measuring = active
        if not active:
            self._active_measurement = None
        for widget in (
            self.cb_out, self.cb_in, self.btn_refresh, self.chk_all_devices,
            self.spin_f0, self.spin_f1, self.spin_duration, self.slider_level,
        ):
            widget.setEnabled(not active)
        self.chk_stereo_measure.setEnabled(not active)
        self.btn_rta.setEnabled(not active)
        self._enable_audition_modes()
        self.btn_mic_cal.setEnabled(not active)
        self.btn_clear_mic_cal.setEnabled(not active)
        self.mobile.sync_controls()
        self._refresh_apo_ui()
        self.measure_strip.setVisible(active)
        self.btn_work_cancel.setEnabled(active)
        self.lbl_meas_status.setVisible(not active)
        self.lbl_work_activity.setVisible(not active)
        if active:
            self._on_measure_progress(0)
        else:
            self.response_overview.set_sweep_progress(None)

    def _update_measurement_guide(self):
        completed = len(self.measure_points)
        active = self._active_measurement
        verifying = bool(active and (active.get("verify") or active.get("repeat_primary")))
        current = active["point_index"] if active else None
        # A new main-seat sweep starts a new set upon completion.
        visible_completed = 0 if current == 0 and not verifying else completed
        visible_count = 5 if max(visible_completed, current or 0) >= 3 else 3
        stale = bool(visible_completed and self.measurement.get("setup") != self._measurement_setup())
        if stale:
            self.lbl_work_count.setText(f"上次测量 · {visible_completed} 个测点")
        elif visible_completed <= 3:
            self.lbl_work_count.setText(f"已完成 {visible_completed} / 3 个测点")
        else:
            self.lbl_work_count.setText(f"已完成 {visible_completed} 个测点")
        for index, (card, status) in enumerate(self.point_cards):
            card.setVisible(index < visible_count)
            if index == current:
                state = "active"
                status.setText("复测中" if verifying else "进行中")
            elif index < visible_completed:
                state = "stale" if stale else "complete"
                status.setText("旧设置" if stale else "已完成")
            else:
                state = "pending"
                status.setText("待测")
            for widget in (card, status):
                if widget.property("state") != state:
                    widget.setProperty("state", state)
                    widget.style().unpolish(widget)
                    widget.style().polish(widget)
        if active:
            return
        if stale:
            self.lbl_work_activity.setText("当前设置与上次不同。可恢复原设置，或从主听位重新开始。")
            return
        if completed >= len(MEASUREMENT_POINTS):
            self.lbl_work_activity.setText("本组 5 个测点已完成，可以试听和复测。")
            return
        if completed < 3:
            self.lbl_work_activity.setText("同一组测点请保持扫频设置、音箱音量和麦克风高度一致。")
        else:
            label, placement = MEASUREMENT_POINTS[completed]
            self.lbl_work_activity.setText(f"可选补测 · {label}。{placement}")

    def _set_measure_activity(self, phase, *, no_move=True):
        params = self._active_measurement
        if params is None:
            return
        index = params["point_index"]
        message = phase
        if index is not None:
            point = MEASUREMENT_POINTS[index][0]
            if params.get("verify"):
                location = f"验证已应用 EQ · {point}"
            elif params.get("repeat_primary"):
                location = f"原位复测 · {point}"
            else:
                location = f"第 {index + 1} 点 · {point}"
            message = f"麦克风位置：{location}。{phase}"
        if no_move:
            message += " 保持麦克风不动。"
        self.lbl_meas_status.setText(message)
        self.lbl_work_activity.setText(message)
        self.lbl_sweep_phase.setText(message)
        self.statusBar().clearMessage()

    def _on_measure_progress(self, value):
        self.work_progress.setValue(value)
        self.response_overview.set_sweep_progress(value / 100)

    def _show_level_check_status(self, text, state=""):
        label = self.lbl_level_check_status
        label.setText(text)
        label.setVisible(bool(text))
        if state != label.property("state"):
            label.setProperty("state", state)
            label.style().unpolish(label)
            label.style().polish(label)

    def _on_level_check_started(self, index, total):
        if not self.btn_work_cancel.isEnabled():
            return
        channel = ("左声道", "右声道")[index] if total == 2 else "单路输出"
        self._set_measure_activity(f"正在检查电平 · {channel}（{index + 1}/{total}）。")

    def _on_level_check_ready(self, result):
        params = self._active_measurement
        if params is None:
            return
        ends_capture = params.get("check_only") or not result["passed"]
        if not self.btn_work_cancel.isEnabled():
            if ends_capture:
                self._on_measure_failed("电平检查已取消")
            return
        self._last_level_setup = params["setup"]
        self._level_check_passed = result["passed"]
        readings = result["readings"]
        channels = ("左", "右") if len(readings) == 2 else ("单路",)
        advice = {
            "clipped": "削波。请降低扫频电平或麦克风输入音量。",
            "weak": "信号过弱。请检查音箱输出和麦克风输入音量。",
            "noisy": "信噪比不足。请暂停其他声音、降低环境噪声后重试。",
            "invalid": "录音异常。请刷新设备或重新连接麦克风。",
        }
        lines = []
        for name, reading in zip(channels, readings, strict=True):
            peak, noise = reading["peak"], reading["noise_rms"]
            levels = [f"{20 * np.log10(level):.1f}" if level > 0 and np.isfinite(level) else "—"
                      for level in (peak, noise)]
            detail = f"{name} · 峰值 {levels[0]} / 底噪 {levels[1]} dBFS"
            issue = reading["issue"]
            lines.append(f"{detail} · {advice[issue]}" if issue else detail)
        passed = result["passed"]
        message = "电平检查通过 · 同一设置下后续测点沿用" if passed else "电平检查未通过"
        if not passed and (params.get("extra_point") or params.get("repeat_primary") or params.get("verify")):
            lines.append("如果调整了扫频电平、音箱音量或麦克风增益，请从主听位重新采集。")
        self._show_level_check_status(message + "\n" + "\n".join(lines), "ok" if passed else "failed")
        if ends_capture:
            self._verify_eq = None
            self._set_measuring(False)
            self.lbl_meas_status.setText(message)
            self.statusBar().showMessage(message, 6000)
            self._restore_previous_eq()
        else:
            self.btn_work_cancel.setText("取消测量")
            self._set_measure_activity("电平已通过，即将开始正式扫频。")

    def _on_sweep_started(self, index, total):
        if not self.btn_work_cancel.isEnabled():
            return
        if total == 2:
            channel = ("左声道", "右声道")[index]
            phase = f"当前扫频：{channel}（{index + 1}/2）。"
            active = self._active_measurement or {}
            if index == 0 and active.get("measure_alignment") and not active.get("extra_point"):
                phase += "左声道扫频后会播放短时序参考音。"
        else:
            phase = "当前扫频：单路输出（1/1）。"
        self._set_measure_activity(phase)

    def _on_measure_processing(self):
        if self.btn_work_cancel.isEnabled():
            self._set_measure_activity("扫频已结束，正在计算本测点结果。", no_move=False)

    def _measurement_setup(self):
        def device_key(spec, specs):
            if spec is None:
                return None
            name, host = spec["name"], spec["hostapi"]
            duplicates = sum((item["name"], item["hostapi"]) == (name, host) for item in specs)
            return name, host, spec["index"] if duplicates > 1 else None

        return (
            (device_key(self._sel_out_spec(), self._out_specs),
             self.mobile.spec or device_key(self._sel_in_spec(), self._in_specs)),
            self.spin_f0.value(), self.spin_f1.value(), self.spin_duration.value(),
            self.slider_level.value(), self.chk_stereo_measure.isChecked(),
        )

    def _capture_settings(self):
        self._update_apo_status()
        if self._measuring or self._eq_busy or self._restore_eq is not None:
            return None
        if self.measure_worker is not None and self.measure_worker.isRunning():
            return None
        out, inp = self._sel_out(), self._sel_in()
        mobile = self.mobile.server if self.mobile.spec else None
        if self.mobile.spec and (not mobile or not mobile.info):
            self.statusBar().showMessage("手机已断开，请重新扫码。", 5000)
            return None
        if out is None or (inp is None and not mobile):
            QMessageBox.warning(self, "提示", "请先选择输出（音箱）和输入（麦克风）设备。")
            return None
        setup = self._measurement_setup()
        return {
            "out": out,
            "in": None if mobile else inp,
            "mobile": mobile,
            "out_spec": self._sel_out_spec(),
            "in_spec": None if mobile else self._sel_in_spec(),
            "duration": self.spin_duration.value(),
            "f0": self.spin_f0.value(),
            "f1": self.spin_f1.value(),
            "amplitude": self.slider_level.value() / 100.0,
            "tail": 1.5,
            "stereo": self.chk_stereo_measure.isChecked(),
            "setup": setup,
            "skip_level_check": self._level_check_passed and setup == self._last_level_setup,
        }

    def _start_level_check(self):
        params = self._capture_settings()
        if params is not None:
            self._start_capture({**params, "check_only": True, "skip_level_check": False, "point_index": None})

    def _start_measure(self, extra_point=False, *, repeat_primary=False, remote=False):
        params = self._capture_settings()
        if params is None:
            return
        setup = params["setup"]
        if (self.mic_calibration and self.mic_calibration.get("device_name")
                and self.mic_calibration["device_name"] != (self._sel_in_spec() or {}).get("name")):
            QMessageBox.warning(self, "麦克风与校准不匹配", "请换回工程使用的麦克风，或在测量设置中清除或更换校准文件。")
            return
        point_index = 0
        if repeat_primary and (not self.measure_points or self.measurement.get("setup") != setup):
            self.statusBar().showMessage("请先在当前设备和扫频设置下完成主听位测量。", 5000)
            return
        if extra_point:
            if not self.measure_points or self.measurement.get("setup") != setup:
                QMessageBox.information(self, "请重新测量", "设备或扫频设置已变更，请先在主听音位开始一组新测量。")
                return
            point_index = len(self.measure_points)
            if point_index >= len(MEASUREMENT_POINTS):
                return
        label, placement = MEASUREMENT_POINTS[point_index]
        preparation = (
            "面向音箱确定左右。保持与主听位相同的麦克风朝向、高度和音箱音量。"
            if extra_point else
            "将麦克风置于耳朵高度，暂停其他声音。首次扫频前请先降低音箱音量。"
        )
        sweep_hint = ("将直接开始正式扫频。" if params["skip_level_check"]
                      else "电平检查通过后会自动开始正式扫频。")
        if not remote and QMessageBox.question(
            self, f"准备测量 · {label}",
            f"{placement}\n{preparation}\n{sweep_hint}请保持麦克风不动。"
            + ("\n保持首次主听位的摆位和音量。本次用于检查重复性。"
               if repeat_primary else "\n开始这次测量后，将建立一组新的测点。"
               if self.measure_points and not extra_point else ""),
            QMessageBox.Ok | QMessageBox.Cancel, QMessageBox.Cancel,
        ) != QMessageBox.Ok:
            return
        params.update({
            "extra_point": extra_point,
            "repeat_primary": repeat_primary,
            "point_index": point_index,
        })
        self._start_capture(params)

    def _start_capture(self, params):
        self._stop_play()
        self._stop_rta()
        # 如果系统 EQ 正开着，先关掉再测：否则测到的响应里已经包含了旧校正，
        # 新生成的校正会叠加在旧校正上，越调越歪。
        if (
            not params.get("verify")
            and self._apo_state.get("eq") is not None
            and self._apo_state.get("installed")
            and self._apo_state.get("applied")
            and self._apo_state.get("enabled")
        ):
            self._disable_eq_before_measure(params)
            return
        self._begin_measure(params)

    def _begin_measure(self, params: dict):
        params = {**params, "noise_preroll": 0.75, "measure_alignment": True}
        self._measure_pending = False
        check_level = not params.get("skip_level_check")
        if check_level:
            self._last_level_setup = None
            self._level_check_passed = False
            self._show_level_check_status("")
        self._active_measurement = params
        self._set_measuring(True)
        self.btn_work_cancel.setText("取消检查" if check_level else "取消测量")
        self._set_measure_activity("正在准备电平检查。" if check_level else "沿用已通过的电平检查，正在准备扫频。")
        worker = MeasurementWorker(params["out"], params["in"], params, self)
        self.measure_worker = worker
        worker.progress.connect(self._on_measure_progress)
        worker.level_check_started.connect(self._on_level_check_started)
        worker.level_check_ready.connect(self._on_level_check_ready)
        worker.sweep_started.connect(self._on_sweep_started)
        worker.processing.connect(self._on_measure_processing)
        worker.result_ready.connect(self._on_measure_finished)
        worker.error.connect(self._on_measure_failed)
        worker.start()

    def _start_verify_measure(self, *, remote=False):
        params = self._capture_settings()
        if params is None:
            return
        if not self._apo_state.get("enabled") or not self._apo_state.get("eq"):
            QMessageBox.information(
                self,
                "复测已应用 EQ",
                "请先启用系统 EQ，再用相同的设备和摆位复测。",
            )
            return
        reason = self._verification_issue(self._current_output_endpoint())
        if reason:
            QMessageBox.information(self, "需要有效的主听位基准", reason)
            return
        preparation = "将麦克风放回第一次测量的主听位，保持原朝向、高度和音箱音量。"
        if not params["skip_level_check"]:
            preparation += "电平检查通过后自动复测。"
        if not remote and QMessageBox.question(
            self, "验证前复位麦克风", preparation,
            QMessageBox.Ok | QMessageBox.Cancel, QMessageBox.Cancel,
        ) != QMessageBox.Ok:
            return
        self._verify_eq = dict(self._apo_state["eq"])
        self._start_capture({**params, "verify": True, "point_index": 0})

    def _disable_eq_before_measure(self, params: dict):
        self._measure_pending = True
        self._restore_eq = dict(self._apo_state["eq"])
        self._active_measurement = params
        self._set_measuring(True)
        self.btn_work_cancel.setText("取消检查" if params.get("check_only") else "取消测量")
        self._set_measure_activity("正在暂时关闭旧 EQ。")
        saved_eq = self._apo_state["eq"]
        worker = ApplyWorker(
            saved_eq["text"],
            saved_eq["preamp"],
            enabled=False,
            reload=False,
            parent=self,
        )
        self.apply_worker = worker
        worker.done.connect(lambda res: self._on_eq_off_for_measure(res, params))
        worker.start()

    def _on_eq_off_for_measure(self, result: dict, params: dict):
        self._update_apo_status()
        if not self._measure_pending:
            self._restore_previous_eq()
            return
        if not result.get("ok"):
            self._restore_eq = None
            self._measure_pending = False
            self._set_measuring(False)
            detail = str(result.get("message", ""))
            self.lbl_meas_status.setText(f"无法关闭原有 {APP_NAME} 校正。")
            QMessageBox.warning(self, "测量未开始", f"先关闭原有 {APP_NAME} 校正再测量。\n{detail}")
            return
        phase = "即将扫频" if params.get("skip_level_check") else "即将检查电平"
        self._set_measure_activity(f"旧 EQ 已关闭，{phase}。")
        QTimer.singleShot(300, lambda: self._begin_measure(params) if self._active_measurement is params else None)

    def _cancel_measure(self):
        if self._measure_pending:
            self._measure_pending = False
            self._set_measuring(False)
            self.lbl_meas_status.setText("本测点已取消，可以重新开始。")
            if self.apply_worker is None or not self.apply_worker.isRunning():
                self._restore_previous_eq()
            return
        if self.measure_worker is not None and self.measure_worker.isRunning():
            self.btn_work_cancel.setEnabled(False)
            self._set_measure_activity("正在停止测试信号。", no_move=False)
            self.measure_worker.cancel()

    def _on_measure_finished(self, result: dict):
        if result.get("mobile_capture"):
            server = (self._active_measurement or {}).get("mobile")
            if not server or not server.info or not self.btn_work_cancel.isEnabled():
                self._on_measure_failed("手机测量已取消，保留原测点。")
                return
        self._set_measuring(False)
        if result.get("verify"):
            self._finish_verify_measure(result)
            return
        if result.get("repeat_primary"):
            self._finish_repeat_measure(result)
            return
        problem = self._recording_issue(result)
        point = MEASUREMENT_POINTS[result.get("point_index", 0)][0]
        extra = result.get("extra_point")
        if extra and not problem and (result.get("channels"), result.get("fs")) != (
            self.measurement.get("channels"), self.measurement.get("fs")
        ):
            problem = "声道数或采样率与主听位不同。请检查设备。"
        if problem:
            message = f"{point}未通过。{problem}"
            self._invalidate_level_check(message)
            self.lbl_meas_status.setText(message)
            self.statusBar().showMessage(message)
            self._restore_previous_eq()
            return
        if extra:
            self.measure_points.append(result)
        else:
            self._clear_verification()
            self.measurement = result
            self._repeat_measurement = None
            self.measure_points = [result]
            self._disabled_room_filters.clear()
        self._mark_latest_response(len(self.measure_points) - 1)
        should_try = (not result.get("mobile_capture") and len(self.measure_points) == 3 and self.chk_auto_apply.isChecked()
                      and not self.chk_guide.isChecked())
        guided = not extra and self.chk_guide.isChecked()
        generated = (should_try or guided) and self._auto_tune()
        if not generated:
            self._recompute()
        points = len(self.measure_points)
        channels = "左右声道" if result.get("channels") == 2 else "单声道"
        next_step = "可生成主听位全频方案。" if points < 3 else "可生成智能方案并试听。"
        self.lbl_meas_status.setText(f"{point}完成 · 已采集 {points} 点 · {channels}。{next_step}")
        if generated:
            self._update_apo_status()
        if guided and generated:
            self._open_workbench_stage("plan")
            self.lbl_meas_status.setText("主听位方案已生成。下一步试听，确认后再应用。")
        auto = (
            should_try and generated
            and bool(self.current_eq.get("room_filters", self.current_eq["filters"])
                     or self.current_eq.get("spectral_filters") or np.any(self.current_eq["gains"]))
            and self._apo_state.get("attached") == 1
            and not self._system_apply_issue()
        )
        if auto:
            self.lbl_meas_status.setText("测量完成，正在自动应用新校正…")
            self.statusBar().showMessage("正在自动应用新校正…")
            if self._run_apply(enabled=True, auto=True, restore_on_failure=True):
                return
        self.statusBar().showMessage(f"{point}测量完成", 5000)
        self._restore_previous_eq()

    def _finish_repeat_measure(self, result):
        issue = self._recording_issue(result)
        if not issue and (result.get("fs"), result.get("channels"), result.get("setup")) != (
            self.measurement.get("fs"), self.measurement.get("channels"), self.measurement.get("setup")
        ):
            issue = "原位复测的采样率、声道或测量设置与主听位不同。"
        if not issue:
            self._repeat_measurement = result
            self._mark_latest_response("repeat")
            self._recompute()
        else:
            self._invalidate_level_check(issue)
        message = issue or "主听位重复性已更新。可重新生成智能建议。"
        self.lbl_meas_status.setText(message)
        self.lbl_work_activity.setText(message)
        self.statusBar().showMessage(message, 5000)
        self._restore_previous_eq()

    @staticmethod
    def _recording_issue(result):
        peak = result.get("clip", 0.0)
        peaks = result.get("channel_peaks") or ()
        levels = " / ".join(f"{20 * np.log10(max(level, 1e-9)):.1f}" for level in peaks)
        detail = f" 各声道峰值 {levels} dBFS。" if levels else ""
        if not np.isfinite(peak):
            return "录音数据异常，请重新测量。"
        if peak > audio.MAX_RECORDING_PEAK:
            return "录音削波。请降低扫频电平或麦克风输入音量后重测。" + detail
        snr = result.get("snr")
        if snr is not None:
            # A single clean bin is insufficient to distinguish a sweep from room noise.
            if tuning.usable_sweep_bands(snr, result.get("f0", 20), result.get("f1", 20000)) < 3:
                return "可用扫频频段太少。请降低环境噪声或提高录音电平后重测。" + detail
        elif peak < audio.MIN_RECORDING_PEAK:
            return "录音电平过低。请提高麦克风输入音量后重测。" + detail
        return ""

    def _restore_previous_eq(self):
        if self.apply_worker is not None and self.apply_worker.isRunning():
            QTimer.singleShot(100, self._restore_previous_eq)
            return
        eq = self._restore_eq
        self._restore_eq = None
        if eq is not None:
            self._run_apply(enabled=True, auto=True, eq=eq)

    def _finish_verify_measure(self, result: dict):
        captured_eq, self._verify_eq = self._verify_eq, None
        self._update_apo_status()
        problem = self._recording_issue(result)
        if problem:
            self._invalidate_level_check(problem)
        if not problem and (result.get("fs"), result.get("channels")) != (
            self.measurement.get("fs"), self.measurement.get("channels")
        ):
            problem = "复测的声道数或采样率与主听位不同，请检查设备后重测。"
        if not problem and (not captured_eq or not self._apo_state.get("enabled") or captured_eq != self._apo_state.get("eq")):
            problem = "扫频期间系统 EQ 已变化，请重新复测。"
        if problem:
            self.lbl_meas_status.setText(problem)
            self.lbl_work_activity.setText(problem)
            self.statusBar().showMessage("复测未通过")
            QMessageBox.warning(self, "复测未通过", problem)
            return
        self.verify_curve = {**result, "applied_preamp_db": captured_eq["preamp"], "applied_eq_text": captured_eq["text"]}
        self._mark_latest_response("verify")
        self._refresh_response_view()
        self._refresh_plan_chart()
        self._refresh_time_domain()
        self._refresh_apo_ui()
        self.statusBar().showMessage("复测完成")
        self._report_verification(captured_eq)

    def _clear_verification(self):
        self.verify_curve = None
        self.plot_resp.set_verify(None, None)
        self._refresh_response_view()
        self._refresh_plan_chart()
        self._refresh_time_domain()

    def _verification_matches_preview(self):
        preview = self.current_eq
        verify = self.verify_curve
        return bool(preview and verify and (preview["text"], preview["preamp"]) == (
            verify.get("applied_eq_text"), verify.get("applied_preamp_db")
        ))

    def _report_verification(self, eq):
        base = self.measurement
        after = self.verify_curve
        graphic_line = next((line for line in eq["text"].splitlines() if line.startswith("GraphicEQ:")), "")
        graphic = dsp.parse_graphic_eq(graphic_line)
        filters = tuning.parse_filters(eq["text"])
        balance = tuning.parse_balance_db(eq["text"])
        low, high = self._measured_band()
        low, high = max(low, after["f0"]), min(high, after["f1"])
        fraction = float(self.cb_smooth.currentData() or 6)
        channel_data = tuple(point.get("channel_db") for point in (base, after))
        stereo = all(data is not None and len(data) == 2 for data in channel_data)
        channels = ("L", "R") if stereo else ("all",)
        lines = []
        before_delay = base.get("arrival_difference_ms")
        after_delay = after.get("arrival_difference_ms")
        if before_delay is not None and after_delay is not None:
            lines.append(f"右减左到达时差 {before_delay:+.2f} → {after_delay:+.2f} ms。")
        if high > low:
            grid = np.geomspace(low, high, 640)
            usable = (tuning.trusted_bins(grid, base.get("snr"), base["f0"], base["f1"])
                      & tuning.trusted_bins(grid, after.get("snr"), after["f0"], after["f1"]))
            grid = grid[usable]
            if len(grid) >= 8:
                reference = self._response_reference(fraction)
                offset = self._verification_offset(eq["preamp"])
                verified_preamp = eq["preamp"] if offset is not None else 0.0
                current = self.current_eq
                current_target = offset is not None and current and current.get("target") is not None and (
                    current["text"], current["preamp"]) == (eq["text"], eq["preamp"])
                target = np.interp(grid, base["f"], current["target"]) if current_target else None
                focus = None
                if target is not None and self._auto_plan is not None:
                    fit_low = max(low, self.spin_low_limit.value())
                    fit_high = min(high, self._auto_plan.tone_high_hz, base["fs"] * 0.45)
                    if fit_high > fit_low:
                        bins = np.geomspace(fit_low, fit_high, 360)
                        trusted, _ = self._measurement_evidence(
                            base["f"], single_position=self._auto_plan.single_position
                        )
                        usable_focus = tuning.trusted_bins(bins, after.get("snr"), after["f0"], after["f1"])
                        if trusted is not None:
                            usable_focus &= np.interp(bins, base["f"], trusted) > 0.999
                        if usable_focus.sum() >= 8:
                            focus = bins[usable_focus]
                            focus_target = np.interp(focus, base["f"], current["target"])
                            focus_reference = self._response_reference(12)
                for channel in channels:
                    before = np.interp(grid, base["f"], self._smoothed_response(base, fraction, channel=channel))
                    predicted = np.interp(
                        grid, base["f"], self._smoothed_response(base, fraction, filters, graphic, channel, balance)
                    )
                    observed = np.interp(grid, after["f"], self._smoothed_response(after, fraction, channel=channel))
                    if offset is not None:
                        observed += offset
                    label = {"L": "左声道", "R": "右声道", "all": "主听位"}[channel]
                    result = dsp.describe_verification(
                        predicted - before + verified_preamp, observed - before + verified_preamp,
                        shared_reference=offset is not None,
                    )
                    lines.append(f"{label} · {result}")
                    affected = np.abs(predicted - before) >= 1
                    if target is not None and affected.any():
                        deviations = [
                            np.sqrt(np.mean((curve[affected] - reference - target[affected]) ** 2))
                            for curve in (before, predicted, observed)
                        ]
                        old, modeled, actual = deviations
                        lines.append(f"调整频段与目标的偏差 · 原始 {old:.1f} / 预估 {modeled:.1f} / 实测 {actual:.1f} dB RMS")
                    if focus is not None:
                        # Use identical frequency bins and the original level for all three curves.
                        responses = (
                            (base, self._smoothed_response(base, 12, channel=channel)),
                            (base, self._smoothed_response(base, 12, filters, graphic, channel, balance)),
                            (after, self._smoothed_response(after, 12, channel=channel) + offset),
                        )
                        errors = np.stack([np.interp(focus, point["f"], curve) - focus_reference - focus_target
                                           for point, curve in responses])
                        old, modeled, actual = np.sqrt(np.mean(errors ** 2, axis=1))
                        lines.append(f"主听位 {fit_low:g}–{fit_high:g} Hz · 原始 {old:.2f} / "
                                     f"预估 {modeled:.2f} / 实测 {actual:.2f} dB RMS")
                        hf = focus >= tuning.HIGH_TREBLE_HZ
                        if hf.sum() >= 12:
                            old, modeled, actual = np.sqrt(np.mean(errors[:, hf] ** 2, axis=1))
                            lines.append(f"高频 · 与目标偏差 · 原始 {old:.2f} / "
                                         f"预估 {modeled:.2f} / 实测 {actual:.2f} dB RMS")
                if any(balance) and stereo:
                    fs = base.get("fs", 48000)
                    left, right = (tuning.combined_response(grid, filters, fs, channel) for channel in channels)
                    expected = np.median(left - right) + balance[0] - balance[1]
                    before, observed = map(np.asarray, channel_data)
                    delta = (np.interp(grid, after["f"], observed[0] - observed[1])
                             - np.interp(grid, base["f"], before[0] - before[1]))
                    lines.append(f"左减右的电平变化 · 预期 {expected:+.1f} dB · 实测 {np.median(delta):+.1f} dB")
        summary = "\n".join(lines) if lines else "有效频段不足，暂时无法验证这份 EQ。"
        evidence = review.evaluate(self, after) if self._verification_matches_preview() else None
        if evidence:
            summary = review.describe(evidence) + "\n\n" + summary
        after.update(evidence=evidence, summary=summary, target_snapshot=review.snapshot(self))
        self._refresh_apo_ui()
        self.lbl_meas_status.setText(summary.replace("\n", " "))
        if not self.mobile.spec:
            QMessageBox.information(self, "复测结果", summary)

    def _smoothed_response(self, point, fraction, filters=(), graphic=None, channel="all", balance=(0.0, 0.0)):
        f = point["f"]
        fs = point.get("fs", 48000)
        data = point.get("channel_db")
        if data is not None and len(data) == 2 and (
            channel != "all" or any(balance) or any(b.channel != "all" for b in filters)
        ):
            if channel == "all":
                curves = [data[i] + tuning.combined_response(f, filters, fs, name) + balance[i]
                          for i, name in enumerate(("L", "R"))]
                db = dsp.mean_power_db(curves)
            else:
                index = int(channel == "R")
                db = data[index] + tuning.combined_response(f, filters, fs, channel) + balance[index]
        else:
            db = point["raw_db"] + tuning.combined_response(f, filters, fs, channel)
        db = dsp.apply_mic_calibration(f, db, self.mic_calibration)
        if graphic is not None:
            centers, gains = graphic
            db += np.interp(np.log(np.maximum(f, 1e-9)), np.log(centers), gains)
        return dsp.smooth_db(f, 10 ** (db / 20), fraction)

    def _response_reference(self, fraction):
        baseline = self._smoothed_response(self.measurement, fraction)
        return dsp.log_level_reference(self.measurement["f"], baseline)

    def _expected_response(self, point, eq, fraction, reference):
        return self._smoothed_response(
            point, fraction, eq["filters"], (eq["centers"], eq["gains"]), balance=eq["balance_db"]
        ) - reference

    def _verification_offset(self, preamp):
        base = self.measurement.get("capture_reference_db")
        after = self.verify_curve.get("capture_reference_db")
        # Compare the EQ shape on the original measurement's scale, excluding the global preamp.
        return after - base - preamp if base is not None and after is not None else None

    def _verified_response(self, fraction, reference):
        point = self.verify_curve
        response = self._smoothed_response(point, fraction)
        offset = self._verification_offset(point.get("applied_preamp_db", 0.0))
        return response + offset - reference if offset is not None else dsp.normalize_log_db(point["f"], response)

    def _on_measure_failed(self, message: str):
        self._verify_eq = None
        cancelled = "已取消" in message
        if not cancelled:
            self._invalidate_level_check(message)
        self._restore_previous_eq()
        self._set_measuring(False)
        self.lbl_meas_status.setText(message)
        self.lbl_work_activity.setText(message)
        self.statusBar().showMessage(message)
        if not cancelled and not self.mobile.spec:
            QMessageBox.warning(self, "测量未完成", message)

    def _invalidate_level_check(self, message):
        self._level_check_passed = False
        self._last_level_setup = self._measurement_setup()
        self._show_level_check_status(message, "failed")
        self._refresh_apo_ui()

    def _toggle_demo(self):
        if self.measurement and self.measurement.get("demo"):
            self.measurement = None
            self._clear_ref()
            self._clear_verification()
            self._recompute()
            self.lbl_meas_status.setText("已退出演示，可调整宽带 EQ 或测量实际设备。")
        else:
            self._run_demo()

    def _run_demo(self):
        self._stop_rta()
        try:
            fs, rec, sweep = demo.demo_measurement(duration=6.0)
            ir = dsp.deconvolve_sweep(rec, sweep, 20.0, 20000.0, fs)
            ir = dsp.window_ir(ir, fs)
            f, mag = dsp.magnitude_response(ir, fs)
            db = dsp.normalize_db(f, 20 * np.log10(mag + 1e-12))
            self._clear_ref()
            self._clear_verification()
            self.measure_points = []
            self._repeat_measurement = None
            self._disabled_room_filters.clear()
            self.measurement = {
                "fs": fs,
                "f": f,
                "raw_db": db,
                "impulses": [ir],
                "clip": 0.8,
                "demo": True,
                "duration": 6.0,
            }
            self._mark_latest_response("demo")
            self._recompute()
            self.lbl_meas_status.setText("已加载演示数据（虚拟房间响应，无需真实设备）。")
            self.statusBar().showMessage("演示数据已加载")
        except Exception as exc:  # noqa: BLE001
            QMessageBox.warning(self, "演示模式", f"生成演示数据失败：{exc}")

    # ---------------------------------------------------------------- EQ 计算

    def _auto_tune_issue(self, *, single_position=False):
        m = self.measurement
        if not m:
            return "先测主听位。完成一点即可调音，也可继续测左右两点。"
        if not m.get("demo"):
            if not self.measure_points:
                return self._recording_issue(m) or "需要一个通过检查的主听位测点。"
            setup = m.get("setup")
            if setup and setup != self._measurement_setup():
                return "设置与这组测量不同。请恢复原设置，或重测主听位。"
        low, high = self._measured_band(single_position=single_position)
        if high <= low:
            return "扫频范围与麦克风校准范围没有重叠。"
        return ""

    def _measured_band(self, *, single_position=False):
        points = [self.measurement] if single_position else self.measure_points or [self.measurement]
        low = max(point.get("f0", 20) for point in points)
        high = min(point.get("f1", 20000) for point in points)
        if self.mic_calibration:
            low = max(low, self.mic_calibration["f"][0])
            high = min(high, self.mic_calibration["f"][-1])
        return low, high

    def _measurement_evidence(self, f, *, single_position=False):
        """Return usable frequency bins and a short report for the current measurement set."""
        points = self.measure_points or [self.measurement]
        if single_position:
            points = points[:1]
        low, high = self._measured_band(single_position=single_position)
        bins = (f >= low) & (f <= high)
        has_noise = any(point.get("snr") is not None for point in points)
        masks = np.array([tuning.trusted_bins(f, point.get("snr"), point.get("f0", 20), point.get("f1", 20000))
                          for point in points])
        trusted = masks.all(axis=0)
        report = []
        if has_noise and bins.any():
            bands = np.geomspace(max(20, low), high, 96)
            coverage = np.mean(np.interp(bands, f, trusted) > 0.999)
            report.append(f"底噪检查 · {coverage:.0%} 有效频带通过")
        repeat = self._repeat_measurement
        if repeat is not None and self.measure_points:
            base = self.measurement
            base_db = np.atleast_2d(base.get("channel_db", base["raw_db"]))
            repeat_db = np.atleast_2d(repeat.get("channel_db", repeat["raw_db"]))
            changes = []
            for original, repeated in zip(base_db, repeat_db, strict=True):
                first = dsp.smooth_db(f, 10 ** (original / 20), 12)
                second = dsp.smooth_db(repeat["f"], 10 ** (repeated / 20), 12)
                changes.append(dsp.normalize_log_db(f, first) -
                               dsp.normalize_log_db(f, np.interp(f, repeat["f"], second)))
            delta = np.max(np.abs(changes), axis=0)
            trusted &= tuning.trusted_bins(f, repeat.get("snr"), repeat["f0"], repeat["f1"])
            band = np.geomspace(max(40, low), min(10000, high), 96)
            if band[-1] > band[0]:
                rms = np.sqrt(np.mean(np.interp(band, f, delta) ** 2))
                report.append(f"主听位重复差 {rms:.1f} dB RMS")
            trusted &= delta <= 2
        return (trusted if has_noise or repeat is not None else None), " · ".join(report)

    def _spatial_responses(self, fraction, include_channels=False):
        def responses(point):
            freq = point["f"]
            raw = dsp.apply_mic_calibration(freq, point["raw_db"], self.mic_calibration)
            smooth = dsp.smooth_db(freq, 10 ** (raw / 20), fraction)
            normalized = dsp.normalize_log_db(freq, smooth)
            channels = point.get("channel_db")
            speaker_curves = ()
            if include_channels and channels is not None and len(channels) == 2:
                offset = normalized[0] - smooth[0]
                speaker_curves = [
                    dsp.smooth_db(freq, 10 ** (dsp.apply_mic_calibration(freq, ch, self.mic_calibration) / 20), fraction)
                    + offset for ch in channels
                ]
            return dsp.normalize_log_db(freq, raw), normalized, speaker_curves

        f = self.measurement["f"]
        raw, primary, main_channels = responses(self.measurement)
        spatial = [primary]
        channel_checks = list(main_channels)
        for point in self.measure_points[1:]:
            _, db, channels = responses(point)
            spatial.append(np.interp(f, point["f"], db))
            channel_checks.extend(np.interp(f, point["f"], ch) for ch in channels)
        if len(channel_checks) != 2 * len(spatial):
            channel_checks = []
        return raw, spatial, channel_checks

    def _tune_main_seat(self):
        self._open_workbench_stage("plan")
        self._auto_tune(single_position=True)

    def _auto_tune(self, *, single_position=None):
        if single_position is None:
            single_position = 0 < len(self.measure_points) < 3
        problem = self._auto_tune_issue(single_position=single_position)
        if problem:
            self.statusBar().showMessage(problem, 5000)
            return False
        m = self.measurement
        _, spatial, channel_checks = self._spatial_responses(12, include_channels=True)
        if single_position:
            spatial, channel_checks = spatial[:1], channel_checks[:2]
        trusted, _ = self._measurement_evidence(m["f"], single_position=single_position)
        target_shape = None
        if self.chk_lock_target.isChecked():
            target_shape = (self.spin_tilt.value(), self.spin_bass.value(),
                            self.spin_bass_fc.value(), self.spin_treble_start.value())
        plan = tuning.plan_auto_tune(m["f"], spatial, *self._measured_band(single_position=single_position),
                                    m.get("fs", 48000), calibrated=self.mic_calibration is not None,
                                    channel_checks=channel_checks, trusted=trusted, target_shape=target_shape,
                                    room_gain=self._locked_room_gain, repeated=self._repeat_measurement is not None,
                                    single_position=single_position)
        self._auto_plan = plan
        self._room_fit_cache = None
        self._spectral_fit_cache = None
        self._auto_source = (m, len(self.measure_points), self.mic_calibration, self._repeat_measurement)
        if single_position and self.chk_auto_alignment.isChecked():
            self._apply_measured_alignment(refresh=False)
        self._restore_suggestion()
        profile = preferences.read(self)
        if profile["auto"] and profile["history"] and not m.get("demo"):
            preferences.apply(self, profile)
        if single_position:
            message = "主听位全频方案已生成。可进入 A/B 试听。"
        elif len(self.measure_points) >= 3:
            message = "多点全频方案已生成。可查看各测点的预估变化，或进入 A/B 试听。"
        else:
            message = "演示方案已生成。"
        self.statusBar().showMessage(message, 6000)
        return True

    def _tuning_controls(self):
        return (
            self.spin_tilt, self.spin_bass, self.spin_bass_fc, self.spin_treble_start,
            self.spin_low_limit, self.spin_high_limit, self.spin_maxcut, self.spin_maxboost,
            self.spin_filter_count, self.slider_strength, self.cb_smooth,
            self.spin_tone_low, self.spin_presence, self.spin_tone_high, self.spin_spectral_strength, self.cb_points,
        )

    def _lock_target(self, enabled):
        self._locked_room_gain = (self.current_eq or {}).get("room_gain", 0.0) if enabled else None
        self._schedule_update()

    def _suggested_values(self):
        plan = self._auto_plan
        return (
            plan.tilt, plan.bass, plan.bass_fc, plan.treble_start_hz,
            plan.low_hz, plan.high_hz, -plan.max_cut, plan.max_boost,
            plan.max_filters, plan.room_strength, plan.smooth_fraction,
            0, 0, 0, 100 if self.measure_points else 0, plan.graphic_points,
        )

    def _restore_suggestion(self):
        self._expire_auto_plan()
        if self._auto_plan is None:
            return
        self._disabled_room_filters.clear()
        controls = self._tuning_controls()
        with ExitStack() as stack:
            for control in (*controls, self.cb_bass_target):
                stack.enter_context(QSignalBlocker(control))
            self.cb_bass_target.setCurrentIndex(0)
            self.spin_high_limit.setMinimum(max(100, 2 * self._auto_plan.low_hz))
            self.spin_maxboost.setMaximum(self._auto_plan.max_boost)
            for control, value in zip(controls, self._suggested_values(), strict=True):
                if isinstance(control, QComboBox):
                    control.setCurrentIndex(control.findData(value))
                else:
                    control.setValue(value)
        self.lbl_strength.setText(f"{self.slider_strength.value()}%")
        self._update_timer.stop()
        self._recompute()

    def _update_tuning_panel(self, *_):
        self.lbl_sidebar_targets.setText(f"目标斜率 {self.spin_tilt.value():+.1f} dB/oct\n"
                                        f"低频目标 {self.spin_bass.value():+.1f} dB")
        room = f"房间校正 · {self.spin_low_limit.value():g}–{self.spin_high_limit.value():g} Hz"
        self.btn_advanced.setText(room + ("  −" if self.btn_advanced.isChecked() else "  ＋"))
        self.btn_dock_room.setText(room)
        tone = "全频 EQ"
        if self._spectral_filters:
            tone += f" · 中高频 {self.spin_spectral_strength.value():g}%"
        self.btn_tone_options.setText(tone + ("  −" if self.btn_tone_options.isChecked() else "  ＋"))
        self.btn_dock_tone.setText(tone)
        self.lbl_smart_tone.setText("  ".join(
            f"{name} {control.value():+g}" for name, control in
            zip(preferences.NAMES, preferences.controls(self), strict=True)) + " dB")
        self.spin_spectral_strength.setEnabled(bool(self._spectral_filters))
        self.lbl_auto_upper.setText(self._spectral_summary())
        controls = self._tuning_controls()
        suggested = self._suggested_values() if self._auto_plan else (None,) * len(controls)
        changes = []
        for control, value in zip(controls, suggested, strict=True):
            hint = self._tuning_hints.setdefault(control, control.toolTip())
            text = hint
            changed = False
            if value is not None:
                if isinstance(control, QComboBox):
                    changed = control.currentData() != value
                    display = control.itemText(control.findData(value))
                else:
                    changed = control.value() != value
                    suffix = control.suffix() if isinstance(control, StepSpinBox) else "%"
                    display = f"{value:g}{suffix}"
                text = f"{hint}\n智能建议 {display}".strip()
                if changed:
                    changes.append(control.accessibleName())
            control.setToolTip(text)
            if control.property("tuningEdited") != changed:
                control.setProperty("tuningEdited", changed)
                control.style().unpolish(control)
                control.style().polish(control)
        changed_filters = any(filt in self._disabled_room_filters for filt in (*self._room_filters, *self._spectral_filters))
        if changed_filters:
            changes.append("滤波器启停")
        if self.measurement is None:
            message = "测完主听位即可一键调音。补齐左右两点可生成多点方案。"
        elif self._auto_plan is None:
            message = "当前为手动预览。可根据这组测量生成新建议。"
        elif changes:
            message = "已手动修改 · " + "、".join(changes)
        else:
            message = "正在预览智能建议。可直接修改下方参数。"
        self.lbl_sidebar_plan.setText(message)
        self.btn_restore_suggestion.setVisible(self._auto_plan is not None and bool(changes))

    def _expire_auto_plan(self):
        if self._auto_source is None:
            return
        measurement, count, calibration, repeat = self._auto_source
        if (measurement is self.measurement and count == len(self.measure_points)
                and calibration is self.mic_calibration and repeat is self._repeat_measurement):
            return
        with QSignalBlocker(self.slider_strength), QSignalBlocker(self.spin_maxboost), QSignalBlocker(self.spin_spectral_strength):
            self.slider_strength.setValue(0)
            self.spin_maxboost.setValue(0)
            self.spin_spectral_strength.setValue(0)
        self.lbl_strength.setText("0%")
        self._auto_plan = self._auto_source = None
        self._room_fit_cache = None
        self._spectral_fit_cache = None

    def _spectral_summary(self):
        if self._auto_plan is None:
            return "一键调音会检查整个有效测量频段。"
        if not self.measure_points:
            return "中高频校正需要实际测量。"
        if not self._spectral_filters:
            if self._auto_plan.single_position:
                return "主听位的有效中高频范围内暂无值得修正的偏差。"
            return "有效的中高频范围内，暂无多数测点共同支持的调整。"
        active = (self.current_eq or {}).get("spectral_filters", ())
        if not active:
            return "中高频自动校正已旁路。"
        labels = {"all": "", "L": " 左", "R": " 右"}
        changes = []
        for filt in active:
            frequency = f"{filt.frequency:.0f} Hz" if filt.frequency < 1000 else f"{filt.frequency / 1000:.2f} kHz"
            changes.append(f"{frequency} {filt.gain:+.1f} dB{labels[filt.channel]}")
        return f"中高频校正 · {len(active)} 段\n" + " · ".join(changes)

    def _apply_bass_target_preset(self):
        offset = self.cb_bass_target.currentData()
        if offset is not None:
            self.spin_bass.setValue(offset)

    def _sync_bass_target_preset(self, value):
        if self.cb_bass_target.currentData() not in (None, value):
            with QSignalBlocker(self.cb_bass_target):
                self.cb_bass_target.setCurrentIndex(0)

    def _tone_eq(self, f, low, high):
        return dsp.tone_adjustment_db(f, self.spin_tone_low.value(), self.spin_presence.value(),
                                      self.spin_tone_high.value(), low, high)

    def _load_mic_calibration(self):
        path, _ = QFileDialog.getOpenFileName(self, "选择匹配当前麦克风的校准文件", "", "校准文本 (*.txt *.cal *.csv);;所有文件 (*)")
        if not path:
            return
        try:
            with open(path, encoding="utf-8-sig") as fh:
                calibration = dsp.parse_mic_calibration(fh.read())
        except (OSError, ValueError) as exc:
            QMessageBox.warning(self, "无法导入校准", str(exc))
            return
        calibration["device_name"] = (self._sel_in_spec() or {}).get("name")
        self.mic_calibration = calibration
        self.lbl_mic_cal.setText(f"已加载：{os.path.basename(path)}\n请确认文件与麦克风及摆放方向匹配。")
        self._clear_ref()
        self.verify_curve = None
        self.plot_resp.set_verify(None, None)
        self._recompute()

    def _clear_mic_calibration(self):
        self.mic_calibration = None
        self.lbl_mic_cal.setText("可导入与当前麦克风和朝向匹配的校准文件。")
        self._clear_ref()
        self.verify_curve = None
        self.plot_resp.set_verify(None, None)
        self._recompute()

    def _schedule_update(self, *_):
        self._position_only_update = False
        self._update_timer.start()

    def _on_stereo_position_changed(self, x, y):
        self._stereo_position_edited |= bool(x or y)
        self._show_position_label(x, y)
        self._update_position_effect()

    def _show_position_label(self, x, y):
        horizontal = f"{'左' if x < 0 else '右'} {abs(x)}%" if x else "正前方"
        vertical = f"{'下' if y < 0 else '上'} {abs(y)}%" if y else "耳朵高度"
        self.lbl_stereo_position.setText(f"{horizontal} · {vertical}")
        self.btn_center_stereo.setEnabled(bool(x or y))

    def _preview_stereo_position(self):
        return self.stereo_pad.position() if self.chk_spatial_experiment.isChecked() else (0, 0)

    def _update_position_effect(self):
        spec = self._sel_out_spec()
        self.stereo_pad.setEnabled(bool(spec and spec.get("channels", 2) >= 2 and self.chk_spatial_experiment.isChecked()))
        if self.play_worker is not None and self.btn_play_b.isChecked():
            x, y = self._preview_stereo_position()
            gains = tuple(10 ** (db / 20) for db in tuning.stereo_balance_db(x))
            self.play_worker.set_position_effect(gains, y)
        if not self._update_timer.isActive():
            self._position_only_update = True
        self._update_timer.start()
        if self._apo_state.get("enabled") and not self._system_spatial_timer.isActive():
            self._system_spatial_timer.start()
        self._enable_audition_modes()

    def _apply_system_spatial(self, *, enable=False):
        if self._measuring or self._restore_eq is not None:
            return
        if self._eq_busy:
            if not enable:
                self._system_spatial_timer.start()
            return
        state = apo.read_state()
        saved = state.get("eq")
        if not enable and not (state.get("enabled") and saved):
            return
        output = self._sel_out_spec()
        endpoint = self._current_output_endpoint()
        if not (output and output.get("channels", 2) >= 2 and endpoint and endpoint.get("eapo")
                and apo.helper_ready(state.get("path"))):
            return
        if enable and state.get("attached", 0) > 1 and QMessageBox.question(
            self, "多个输出已挂载", "实时声像会影响 Equalizer APO 已挂载的输出。启用系统实时声像？",
            QMessageBox.Ok | QMessageBox.Cancel, QMessageBox.Cancel,
        ) != QMessageBox.Ok:
            return
        if enable:
            self.chk_spatial_experiment.setChecked(True)
        base = saved or {"text": apo.NEUTRAL_GRAPHIC_EQ, "preamp": 0.0}
        fs = (self.measurement or {}).get("fs", 48000)
        text, preamp = tuning.with_spatial_position(base["text"], base["preamp"], self._preview_stereo_position(), fs)
        eq = {"text": text, "preamp": preamp}
        if enable or eq != saved:
            started = self._run_apply(enabled=True, auto=True, eq=eq, expected_eq=None if enable else saved)
            if not started and not enable:
                self._system_spatial_timer.start()

    def _recompute_pending(self):
        self._recompute(keep_playback=self._position_only_update)

    def _on_level_changed(self, value: int):
        self.lbl_level.setText(f"{value}%")
        self._refresh_apo_ui()

    def _change_room_filter(self, item):
        filt = item.data(Qt.UserRole)
        if filt is None:
            return
        disabled = self._disabled_manual_filters if item.data(Qt.UserRole + 1) else self._disabled_room_filters
        if item.checkState() == Qt.Checked:
            disabled.discard(filt)
        else:
            disabled.add(filt)
        self._schedule_update()

    def _selected_manual_filter(self):
        row = self.room_filter_table.currentRow()
        item = self.room_filter_table.item(row, 0) if row >= 0 else None
        return item.data(Qt.UserRole) if item is not None and item.data(Qt.UserRole + 1) else None

    def _refresh_manual_actions(self):
        selected = self._selected_manual_filter() is not None
        self.btn_edit_manual.setEnabled(selected)
        self.btn_remove_manual.setEnabled(selected)

    def _remove_manual_filter(self):
        selected = self._selected_manual_filter()
        if selected is not None:
            self._manual_filters.remove(selected)
            self._disabled_manual_filters.discard(selected)
            self._schedule_update()

    def _edit_manual_filter(self, selected=None):
        if selected is None and len(self._manual_filters) >= 12:
            self.statusBar().showMessage("手动 PEQ 已有 12 段，请先移除一段。", 5000)
            return
        original = selected or tuning.PeakFilter(1000, -1, 1)
        dialog = QDialog(self)
        dialog.setWindowTitle("编辑手动 PEQ" if selected else "添加手动 PEQ")
        layout = QGridLayout(dialog)
        inputs = []
        for row, (title, bounds, value, digits, step, suffix) in enumerate((
            ("中心频率", (20, 20000), original.frequency, 1, 10, " Hz"),
            ("增益", (-12, 12), original.gain, 1, 0.1, " dB"),
            ("Q 值", (0.1, 20), original.q, 2, 0.1, ""),
        )):
            control = StepSpinBox()
            control.setDecimals(digits)
            control.setRange(*bounds)
            control.setValue(value)
            control.setSingleStep(step)
            control.setSuffix(suffix)
            label = QLabel(title)
            label.setBuddy(control)
            layout.addWidget(label, row, 0)
            layout.addWidget(control, row, 1)
            inputs.append(control)
        channel = SelectBox()
        for label, value in (("两边", "all"), ("左声道", "L"), ("右声道", "R")):
            channel.addItem(label, value)
        channel.setCurrentIndex(channel.findData(original.channel))
        layout.addWidget(QLabel("声道"), 3, 0)
        layout.addWidget(channel, 3, 1)
        actions = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        actions.accepted.connect(dialog.accept)
        actions.rejected.connect(dialog.reject)
        layout.addWidget(actions, 4, 0, 1, 2)
        if dialog.exec() != QDialog.Accepted:
            return
        filt = tuning.PeakFilter(*(control.value() for control in inputs), channel.currentData())
        if filt != selected and filt in self._manual_filters:
            self.statusBar().showMessage("已有一段使用相同参数的手动 PEQ。", 5000)
            return
        if selected is None:
            self._manual_filters.append(filt)
        else:
            self._manual_filters[self._manual_filters.index(selected)] = filt
            if selected in self._disabled_manual_filters:
                self._disabled_manual_filters.discard(selected)
                self._disabled_manual_filters.add(filt)
        self.btn_filter_details.setChecked(True)
        self._schedule_update()

    def _show_filter_details(self, opened):
        count = self.room_filter_table.rowCount()
        title = f"滤波器明细 · {count} 段" if count else "滤波器明细"
        self.btn_filter_details.setText(title + ("  −" if opened else "  ＋"))
        self.btn_filter_details.setEnabled(count > 0)
        if count:
            height = self.room_filter_table.horizontalHeader().sizeHint().height()
            height += min(count, 4) * self.room_filter_table.verticalHeader().defaultSectionSize()
            self.room_filter_table.setFixedHeight(height + 2 * self.room_filter_table.frameWidth())
        self.room_filter_table.setVisible(opened and count > 0)

    def _scroll_to_filter_details(self, opened):
        if opened:
            QTimer.singleShot(0, self, lambda: self.response_scroll.ensureWidgetVisible(self.room_filter_table, 0, 8))

    def _update_tuning_report(self, measurement, filters, dip=None, *, spectral=()):
        self.lbl_plan_metrics.clear()
        self._room_filters = filters
        self._spectral_filters = spectral
        strength = self.slider_strength.value() / 100
        spectral_strength = self.spin_spectral_strength.value() / 100
        table_filters = [
            *((filt, "room", strength) for filt in filters),
            *((filt, "spectral", spectral_strength) for filt in spectral),
            *((filt, "manual", 1) for filt in self._manual_filters),
        ]
        with QSignalBlocker(self.room_filter_table):
            self.room_filter_table.setRowCount(len(table_filters))
            for row, (filt, kind, scale) in enumerate(table_filters):
                manual = kind == "manual"
                active = filt not in (self._disabled_manual_filters if manual else self._disabled_room_filters)
                reason = ("多点均有宽带不足，给予小幅补偿。" if filt.gain > 0
                          else "多点均有明显峰值，给予局部衰减。")
                if self._auto_plan is not None:
                    reason = ("按主听位频响与目标的偏差拟合。" if self._auto_plan.single_position
                              else "降低多数测点在对应声道上的目标偏差。")
                if manual:
                    reason = "手动滤波器，增益可独立编辑。"
                checkbox = QTableWidgetItem()
                checkbox.setFlags(Qt.ItemIsEnabled | Qt.ItemIsUserCheckable | Qt.ItemIsSelectable)
                checkbox.setData(Qt.UserRole, filt)
                checkbox.setData(Qt.UserRole + 1, manual)
                checkbox.setCheckState(Qt.Checked if active else Qt.Unchecked)
                checkbox.setToolTip(reason)
                self.room_filter_table.setItem(row, 0, checkbox)
                applied = filt.gain * scale
                channel = {"all": "两边", "L": "左", "R": "右"}[filt.channel]
                values = (f"{filt.frequency:.1f}", "手动" if manual else f"{filt.gain:+.1f}",
                          f"{applied:+.1f}" if active else "0.0", f"{filt.q:.2f}", channel)
                for column, value in enumerate(values, 1):
                    cell = QTableWidgetItem(value)
                    cell.setFlags(Qt.ItemIsEnabled | Qt.ItemIsSelectable)
                    cell.setToolTip(reason)
                    self.room_filter_table.setItem(row, column, cell)
        self._show_filter_details(self.btn_filter_details.isChecked())
        self._refresh_manual_actions()

        count = len(self.measure_points)
        if measurement is None:
            self.lbl_tuning_diagnostics.setText("测完主听位与左右测点后，这里会显示房间校正建议。")
            return
        f = measurement["f"]
        channel_data = measurement.get("channel_db")
        lines = [f"有效测点 {count} 个。"]
        if self._auto_plan is not None and self._auto_plan.single_position:
            lines.append(f"单点全频方案 · {len(filters)} 段低频滤波，仅依据主听位。")
        elif count < 3:
            lines.append("可按主听位生成单点方案，也可继续补测。")
        elif self._auto_plan is not None:
            cuts = sum(filt.gain < 0 for filt in filters)
            lines.append(f"区域全频方案 · 低频削峰 {cuts} 段、补谷 {len(filters) - cuts} 段。")
        elif filters:
            cuts = sum(filt.gain < 0 and filt.channel == "all" for filt in filters)
            side = sum(filt.channel != "all" for filt in filters)
            lines.append(f"建议削减 {cuts} 段共同峰值、{side} 段单侧峰值，补偿 {len(filters) - cuts - side} 段宽带不足。")
        else:
            lines.append("有效频带内暂无值得校正的低频峰谷。")
        if spectral:
            lines.append(f"中高频 · 找到 {len(spectral)} 段修正，可在滤波器明细逐段试听。")
        if channel_data is not None and len(channel_data) == 2:
            channels = np.stack([dsp.smooth_db(f, 10 ** (ch / 20), 6) for ch in channel_data])
            mid = np.geomspace(300, 2000, 100)
            balance = float(np.median(np.interp(mid, f, channels[0] - channels[1])))
            lines.append(f"主听位 300–2000 Hz 左减右约 {balance:+.1f} dB。")
            if abs(balance) >= 2:
                lines.append("先检查左右音箱音量、摆位和距听音位的距离。")
        if measurement.get("channel_peaks"):
            peak_levels = ["{:.1f}".format(20 * np.log10(max(peak, 1e-9))) for peak in measurement["channel_peaks"]]
            lines.append("录音峰值 " + " / ".join(peak_levels) + " dBFS。")
        if dip and self._auto_plan is None:
            frequency, depth = dip
            lines.append(f"主听位 {frequency:.0f} Hz 附近有约 {depth:.0f} dB 局部凹陷。建议先小幅移动音箱或座位并重测。")
        self.lbl_tuning_diagnostics.setText(" ".join(lines))

    def _recompute(self, *, keep_playback=False):
        self._update_timer.stop()
        self._position_only_update = False
        self._expire_auto_plan()
        delay_ms, trim_db, polarity = self._channel_alignment()
        single_position = bool(self._auto_plan and self._auto_plan.single_position)
        regional = self._auto_plan is not None and not single_position and len(self.measure_points) >= 3
        with QSignalBlocker(self.spin_maxboost):
            self.spin_maxboost.setMaximum(self._auto_plan.max_boost if self._auto_plan is not None and self.measure_points
                                         else tuning.room_boost_limit(self.mic_calibration is not None))
        if not keep_playback:
            player = self.play_worker
            if player is not None and player.isRunning():
                self.slider_pos.setValue(round(1000 * player.position() / max(player.total() - 1, 1)))
            self._stop_play()
            self._play_cache.clear()
        self.btn_clear_ref.setEnabled(self.ref_data is not None)
        tilt = self.spin_tilt.value()
        bass = self.spin_bass.value()
        target_options = {"bass_fc": self.spin_bass_fc.value(), "treble_start_hz": self.spin_treble_start.value()}
        manual_filters = [filt for filt in self._manual_filters
                          if filt.gain and filt not in self._disabled_manual_filters]
        if self.measurement is None:
            self._position_traces = ()
            self._refresh_response_view()
            self._update_position_traces()
            self.plot_resp.set_channels(None, None)
            self.lbl_bass_outcome.clear()
            self.lbl_bass_outcome.hide()
            self._update_tuning_report(None, [])
            f = np.unique(np.r_[np.geomspace(20, 20000, 1000), 1000, self.spin_treble_start.value()])
            empty = np.array([])
            self.plot_resp.set_data(empty, empty, empty, empty)
            target = dsp.target_curve_db(f, tilt, bass, **target_options)
            self.plot_resp.set_target(f, target + curve_editor.offset(f, self._target_nodes))
            self.plot_resp.set_prediction(None, None)
            low_limit = max(65.0, self.spin_low_limit.value())
            tone = self._tone_eq(f, low_limit, 20000)
            if (np.any(tone) or manual_filters or self._stereo_position_edited
                    or any(delay_ms) or any(trim_db) or polarity != (1, 1)):
                self._display_eq(f, tone, (low_limit, 20000), quality_ok=True, manual_filters=manual_filters)
                self.lbl_eq_summary.setText("蓝线显示实际 EQ 调整量。关闭系统 EQ 后可试听 A/B。")
            else:
                self.current_eq = None
                self.plot_corr.set_data(np.array([]), np.array([]))
                self.txt_eq.clear()
                self.lbl_preamp.setText("")
                self.lbl_eq_summary.setText("当前 EQ 为 0 dB。可从主听位开始测量，或手动调整 EQ。")
                self._enable_audition_modes()
            self.lbl_overview.setText("房间校正目标")
            self.response_overview.set_curves(f, target=target)
            self._refresh_plan_chart()
            self._refresh_apo_ui()
            self._refresh_time_domain()
            return
        m = self.measurement
        fraction = float(self.cb_smooth.currentData() or 6)
        f = m["f"]
        max_boost = self.spin_maxboost.value()
        _, spatial, channel_checks = self._spatial_responses(fraction, include_channels=True)
        trusted, evidence = self._measurement_evidence(f, single_position=single_position)
        primary = spatial[0]
        _, supported_peak, _ = dsp.spatial_room_response(spatial[:1] if single_position else spatial)
        measured_lo, usable_hi = self._measured_band(single_position=single_position)
        f_lo = max(self.spin_low_limit.value(), measured_lo)
        points = [m] if single_position else self.measure_points or [m]
        measured_hi = min(point.get("f1", 20000) for point in points)
        f_hi = min(self.spin_high_limit.value(), usable_hi)
        fit_spatial, fit_channels = spatial, channel_checks
        if self._auto_plan is not None and fraction != 12:
            _, fit_spatial, fit_channels = self._spatial_responses(12, include_channels=True)
        if single_position:
            fit_spatial, fit_channels = fit_spatial[:1], fit_channels[:2]
        if fit_channels and any(trim_db):
            fit_channels = [curve + trim_db[index % 2] for index, curve in enumerate(fit_channels)]
        _, fit_supported, _ = dsp.spatial_room_response(fit_spatial)
        room_gain = self._locked_room_gain
        if room_gain is None:
            nominal = dsp.target_curve_db(f, tilt, 0, **target_options)
            room_gain = dsp.estimate_room_gain(f, fit_supported, nominal, f_lo, trusted)
        target = dsp.room_target_db(f, fit_supported, tilt, bass, f_lo, room_gain=room_gain, **target_options)
        fs = m.get("fs", 48000)
        target = target + curve_editor.offset(f, self._target_nodes)
        max_cut = -self.spin_maxcut.value()
        max_filters = int(self.spin_filter_count.value())
        calibrated = self.mic_calibration is not None
        positions = fit_spatial if self.measure_points else []
        if self._auto_plan is None:
            room_filters = tuning.fit_auto_room_filters(
                f, positions, target, f_lo, f_hi, max_cut, fs, calibrated, fit_channels,
                max_boost=max_boost, max_filters=max_filters, trusted=trusted,
            )
        else:
            settings = (self._target_nodes, f_lo, f_hi, max_cut, max_boost, max_filters,
                        tilt, bass, room_gain, trim_db, *target_options.values())
            if self._room_fit_cache is None or self._room_fit_cache[0] != settings:
                room_filters = tuning.fit_listening_position(
                    f, positions, target, f_lo, f_hi, max_cut, fs, calibrated, fit_channels,
                    max_boost=max_boost, max_filters=max_filters, trusted=trusted,
                    repeated=self._repeat_measurement is not None,
                    single_position=single_position, regional=regional,
                )
                self._room_fit_cache = (settings, room_filters)
            room_filters = self._room_fit_cache[1]
        tone_hi = min(measured_hi, self._auto_plan.tone_high_hz) if self._auto_plan else measured_hi
        spectral = ()
        if single_position or regional:
            # Keep the spectral bank stable when auditioning different strengths.
            spectral_key = (self._target_nodes, f_hi, tone_hi, tilt, bass, room_gain,
                            trim_db, *target_options.values(), tuple(room_filters))
            if self._spectral_fit_cache is None or self._spectral_fit_cache[0] != spectral_key:
                spectral = tuning.fit_spectral_filters(
                    f, positions, target, f_hi, tone_hi, fs, calibrated, fit_channels,
                    trusted=trusted, base_filters=room_filters,
                    max_filters=tuning.REGION_SPECTRAL_FILTERS if regional else tuning.MAIN_SEAT_SPECTRAL_FILTERS,
                    single_position=single_position, regional=regional,
                )
                self._spectral_fit_cache = spectral_key, spectral
            spectral = self._spectral_fit_cache[1]
        dip = tuning.strongest_dip(f, primary, f_lo, f_hi)
        self._update_tuning_report(m, room_filters, dip, spectral=spectral)
        strength = self.slider_strength.value() / 100
        active_filters = [
            replace(filt, gain=round(filt.gain * strength, 1))
            for filt in room_filters if filt not in self._disabled_room_filters and round(filt.gain * strength, 1)
        ]
        spectral_strength = self.spin_spectral_strength.value() / 100
        active_spectral = [
            replace(filt, gain=round(filt.gain * spectral_strength, 1))
            for filt in spectral if filt not in self._disabled_room_filters and round(filt.gain * spectral_strength, 1)
        ]
        tone_lo = max(f_lo, dsp.bass_extension_hz(f, supported_peak, min(f_lo, 200), trusted))
        tone = self._tone_eq(f, tone_lo, tone_hi)
        self._display_eq(
            f, tone, (tone_lo, tone_hi),
            quality_ok=not self._recording_issue(m) and usable_hi > measured_lo,
            filters=active_filters, manual_filters=manual_filters, spectral_filters=active_spectral, fs=fs,
        )
        self.current_eq["target"] = target
        self.current_eq["room_gain"] = room_gain
        self._show_seat_fit(target, f_lo, tone_hi, trusted)
        report_positions = fit_spatial if single_position else spatial
        report_channels = fit_channels if single_position else channel_checks
        groups = tuning.stereo_groups(report_positions, report_channels)
        self._show_bass_report(f, groups or (report_positions,), target, f_lo, usable_hi, trusted, evidence, fs)
        self._position_traces = [(f, db) for db in spatial] if not m.get("demo") else ()
        self._refresh_response_view()
        self._refresh_plan_chart()
        scoped = any(self.current_eq["balance_db"]) or any(filt.channel != "all" for filt in self.current_eq["filters"])
        has_stereo_base = m.get("channel_db") is not None and len(m["channel_db"]) == 2
        if self.ref_data is not None:
            self.plot_resp.set_ref(self.ref_data["f"], self.ref_data["db"])
        else:
            self.plot_resp.set_ref(None, None)
        count = "演示" if m.get("demo") else "主听位单点" if single_position else f"{len(spatial)} 个测点"
        room = (f"滤波增益 {self.slider_strength.value()}% · {f_lo:g}–{f_hi:g} Hz"
                if f_hi > f_lo else "测量频带未覆盖房间校正区间")
        gain_range = np.asarray(self.current_eq["channel_corr"])
        summary = f"{count} · {room} · {len(active_filters)} 段房间 PEQ"
        if active_spectral:
            summary += f" · {len(active_spectral)} 段中高频 PEQ"
        if manual_filters:
            summary += f" · {len(manual_filters)} 段手动 PEQ"
        summary += f" · 总 EQ {min(0, gain_range.min()):+.1f} 至 {max(0, gain_range.max()):+.1f} dB。"
        if not self.current_eq["quality_ok"]:
            summary += " 测量电平或范围异常，请重测。"
        elif scoped and not has_stereo_base:
            summary += " 分声道预估需要左右分别测量。"
        elif np.any(gain_range):
            summary += "「校正后预估」虚线对应当前测点。"
        self.lbl_eq_summary.setText(summary)
        self._refresh_apo_ui()
        self._refresh_time_domain()

    def _refresh_time_domain(self):
        if self.tabs.currentWidget() is not self.analysis_tabs or self.analysis_tabs.currentWidget() is not self.time_domain:
            return
        points = [(MEASUREMENT_POINTS[index][0], point) for index, point in enumerate(self.measure_points)]
        if self.measurement and self.measurement.get("demo"):
            points = [("演示测点", self.measurement)]
        eq = self.current_eq if self.current_eq and self.current_eq.get("quality_ok") else None
        self.time_domain.set_measurements(points, eq, self.verify_curve)

    def _refresh_plan_chart(self):
        point = self.measurement
        eq = self.current_eq
        if not point or not eq or "target" not in eq:
            self.plan_overview.set_curves(self.plan_overview.frequencies)
            self._refresh_plan_legend()
            return
        f = point["f"]
        fraction = float(self.cb_smooth.currentData() or 6)
        original = self._smoothed_response(point, fraction)
        reference = dsp.log_level_reference(f, original)
        scoped = any(eq["balance_db"]) or any(p.channel != "all" for p in eq["filters"])
        channels = point.get("channel_db")
        can_predict = eq["quality_ok"] and np.any(eq["channel_corr"]) and (
            not scoped or (channels is not None and len(channels) == 2)
        )
        prediction = self._expected_response(point, eq, fraction, reference) if can_predict else None
        verification = None
        if self._verification_matches_preview():
            verification = np.interp(f, self.verify_curve["f"], self._verified_response(fraction, reference))
        self.plan_overview.set_curves(f, target=eq["target"], response=original - reference,
                                      prediction=prediction, verification=verification)
        self._refresh_plan_legend()

    def _refresh_plan_legend(self):
        plot = self.plan_overview
        if plot.response is None:
            self.lbl_plan_legend.setText("完成主听位测量后可查看频响。")
            self.lbl_plan_legend.setAccessibleName(self.lbl_plan_legend.text())
            return
        colors = current_colors()
        legend = [("smooth", "━", "原始实测"), ("target", "┄", "目标")]
        if plot.prediction is not None:
            legend.append(("corr", "┄", "校正预估"))
        if plot.verification is not None:
            legend.append(("verify", "━", "历史复测" if (self.verify_curve or {}).get("historical") else "应用后复测"))
        self.lbl_plan_legend.setText("　".join(
            f'<span style="color:{colors[color]}; font-weight:700">{mark}{mark}</span> '
            f'<span style="color:{colors["text"]}">{label}</span>' for color, mark, label in legend
        ))
        self.lbl_plan_legend.setAccessibleName("，".join(label for _, _, label in legend))

    def _update_position_traces(self):
        positions = self._position_traces
        key = self._selected_response_key
        excluded = 0 if key == "verify" else key
        self.chk_plot_positions.setEnabled(len(positions) > (1 if isinstance(excluded, int) else 0))
        self.plot_resp.set_positions(positions if self.chk_plot_positions.isChecked() else (), excluded=excluded)

    def _mark_latest_response(self, key):
        self._response_order = [previous for previous in self._response_order if previous != key] + [key]
        self._selected_response_key = key

    def _select_response_point(self):
        self._selected_response_key = self.cb_response_point.currentData()
        self._refresh_response_view()

    def _open_verification_response(self):
        if self.verify_curve is not None:
            self._selected_response_key = "verify"
            self._refresh_response_view()
        self._show_analysis(self.response_scroll)

    def _refresh_response_view(self):
        points = {}
        if self.measurement is not None:
            if self.measurement.get("demo"):
                points["demo"] = ("演示测点", self.measurement)
            else:
                points.update((index, (MEASUREMENT_POINTS[index][0], point)) for index, point in
                              enumerate(self.measure_points or [self.measurement]))
                if self._repeat_measurement is not None:
                    points["repeat"] = ("主听位原位复测", self._repeat_measurement)
                if self.verify_curve is not None:
                    points["verify"] = ("应用后复测", self.verify_curve)
        latest = next((tag for tag in reversed(self._response_order) if tag in points), next(iter(points), None))
        key = self._selected_response_key if self._selected_response_key in points else latest
        self._selected_response_key = key
        choices = [(name + ("（最新）" if tag == latest else ""), tag) for tag, (name, _) in points.items()]
        if not choices:
            choices = [("暂无实测", None)]
        combo = self.cb_response_point
        with QSignalBlocker(combo):
            if choices != [(combo.itemText(i), combo.itemData(i)) for i in range(combo.count())]:
                combo.clear()
                for label, tag in choices:
                    combo.addItem(label, tag)
            combo.setCurrentIndex(combo.findData(key))
        combo.setEnabled(bool(points))
        self.btn_save_ref.setEnabled(bool(points))
        if not points or not self.current_eq or "target" not in self.current_eq:
            self._response_snapshot = None
            self.lbl_response_title.setText("频响与目标")
            return

        name, point = points[key]
        compare = key == "verify"
        shown = self.measurement if compare else point
        f = shown["f"]
        fraction = float(self.cb_smooth.currentData() or 6)
        eq = self.current_eq
        target = np.interp(f, eq["f"], eq["target"])
        smooth = self._smoothed_response(shown, fraction)
        reference = dsp.log_level_reference(f, smooth)
        raw = dsp.apply_mic_calibration(f, shown["raw_db"], self.mic_calibration)
        self.plot_resp.set_data(f, dsp.normalize_log_db(f, raw), smooth - reference, target)
        stereo = shown.get("channel_db") is not None and len(shown["channel_db"]) == 2
        channels = [self._smoothed_response(shown, fraction, channel=ch) - reference for ch in ("L", "R")] if stereo else None
        self.plot_resp.set_channels(f, channels)
        scoped = any(eq["balance_db"]) or any(filt.channel != "all" for filt in eq["filters"])
        prediction = None
        if eq["quality_ok"] and np.any(eq["channel_corr"]) and (stereo or not scoped):
            prediction = self._expected_response(shown, eq, fraction, reference)
        self.plot_resp.set_prediction(f, prediction)
        snapshot = smooth - reference
        if (key == 0 or compare) and self.verify_curve is not None:
            vf = self.verify_curve["f"]
            verified = self._verified_response(fraction, reference)
            label = ("工程历史复测" if self.verify_curve.get("historical") else
                     "复测（当前方案）" if self._verification_matches_preview() else "复测（当时方案）")
            self.plot_resp.set_verify(vf, verified, label)
            if compare:
                f, snapshot = vf, verified
        else:
            self.plot_resp.set_verify(None, None)
        self._update_position_traces()
        self.lbl_response_title.setText("主听位 · 应用后复测对照" if compare else f"{name} · 频响与目标")
        self.lbl_overview.setText(f"{name} · {'最新频响' if key == latest else '所选频响'}")
        self.response_overview.set_curves(f, target=np.interp(f, eq["f"], eq["target"]), response=snapshot)
        self._response_snapshot = {"f": f, "db": snapshot, "name": name}

    def _show_bass_report(self, f, groups, target, low, high, trusted, evidence, fs):
        if len(groups) == 1 and (any(self.current_eq["balance_db"])
                                 or any(filt.channel != "all" for filt in self.current_eq["filters"])):
            self.lbl_bass_outcome.setText((evidence + "\n" if evidence else "") + "请分别测量左右声道以查看低频保留量。")
            self.lbl_bass_outcome.setToolTip("")
            self.lbl_bass_outcome.show()
            return
        names = ("L", "R") if len(groups) == 2 else ("all",)
        rows = [evidence] if evidence else []
        estimates = []
        extremes = []
        for name, group in zip(names, groups, strict=True):
            supported = np.percentile(group, 25, axis=0)
            grid, protected = tuning.protected_bass_band(f, supported, target, low, high)
            if not len(grid):
                estimates.append(["—"] * len(tuning.BASS_BANDS))
                continue
            if trusted is not None:
                protected &= np.interp(grid, f, trusted) > 0.999
            room_gain = tuning.combined_response(grid, self.current_eq["room_filters"], fs, name)
            channel_gain = self.current_eq["channel_corr"][int(name == "R")]
            full_gain = np.interp(grid, f, channel_gain)
            values = []
            for start, end in tuning.BASS_BANDS:
                bins = protected & (grid >= start) & (grid < end)
                values.append(f"{room_gain[bins].mean():+.1f}/{full_gain[bins].mean():+.1f}"
                              if bins.sum() >= 4 else "—")
            estimates.append(values)
            if protected.any():
                candidates = np.flatnonzero(protected)
                index = candidates[int(np.argmin(full_gain[protected]))]
                if full_gain[index] < -0.05:
                    label = {"L": "左", "R": "右", "all": ""}[name]
                    extremes.append(f"{label} {grid[index]:.0f} Hz {full_gain[index]:+.1f} dB".strip())
        rows.append("非峰值低频 · 房间/全案 dB")
        for (start, end), values in zip(tuning.BASS_BANDS, zip(*estimates), strict=True):
            result = f"左 {values[0]} · 右 {values[1]}" if len(values) == 2 else values[0]
            rows.append(f"{start}–{end} Hz  {result}")
        if extremes:
            rows.append("局部最大下降 · " + " / ".join(extremes))
        self.lbl_bass_outcome.setText("\n".join(rows))
        self.lbl_bass_outcome.setToolTip("按固定频段报告对数频率平均变化。— 表示可用频点不足。数字前置增益另计。")
        self.lbl_bass_outcome.show()

    def _show_seat_fit(self, target, low, high, trusted):
        point = self.measurement
        high = min(high, point.get("fs", 48000) * 0.45)
        if self._auto_plan is None or not self.measure_points or high <= low:
            return
        f = point["f"]
        regional = not self._auto_plan.single_position
        points = self.measure_points if regional else [point]
        stereo = all(seat.get("channel_db") is not None and len(seat["channel_db"]) == 2 for seat in points)
        eq = self.current_eq
        if not stereo and (any(eq["balance_db"]) or any(p.channel != "all" for p in eq["filters"])):
            return
        grid = np.geomspace(low, high, 360)
        if trusted is not None:
            grid = grid[np.interp(grid, f, trusted) > 0.999]
        if len(grid) < 8:
            return
        desired = np.interp(grid, f, target)
        treble_low = max(low, tuning.HIGH_TREBLE_HZ)
        treble = np.geomspace(treble_low, high, 96) if high >= treble_low * 1.25 else np.array([])
        if trusted is not None:
            treble = treble[np.interp(treble, f, trusted) > 0.999]
        treble_desired = np.interp(treble, f, target)
        graphic = eq["centers"], eq["gains"]
        scope = "听音区域" if regional else "主听位"
        summary = [f"{scope}预估 · {low:g}–{high:g} Hz · 与目标的偏差"]
        treble_stats = []
        treble_details = []
        treble_limits = []
        measurements = []
        channels = ("L", "R") if stereo else ("all",)
        for index, seat in enumerate(points):
            seat_f = seat["f"]
            reference = dsp.log_level_reference(seat_f, self._smoothed_response(seat, 12))
            position = MEASUREMENT_POINTS[index][0]
            for channel in channels:
                original = self._smoothed_response(seat, 12, channel=channel) - reference
                predicted = self._smoothed_response(seat, 12, eq["filters"], graphic, channel, eq["balance_db"]) - reference
                errors = tuple(np.sqrt(np.mean((np.interp(grid, seat_f, curve) - desired) ** 2))
                               for curve in (original, predicted))
                channel_label = {"L": "左声道", "R": "右声道", "all": "测量通道"}[channel]
                label = f"{position} {channel_label}" if regional and stereo else position if regional else channel_label
                measurements.append((label, errors))
                summary.append(f"{label} {errors[0]:.2f} → {errors[1]:.2f} dB RMS")
                if len(treble) >= 16:
                    original_hf, predicted_hf = (np.interp(treble, seat_f, curve) for curve in (original, predicted))
                    hf_error = [np.mean((curve - treble_desired) ** 2) for curve in (original_hf, predicted_hf)]
                    treble_stats.append(hf_error)
                    change = predicted_hf - original_hf
                    treble_limits.extend((float(change.min()), float(change.max())))
                    if not regional:
                        old, new = np.sqrt(hf_error)
                        treble_details.append(f"{label} {old:.2f} → {new:.2f} dB RMS · EQ {change.min():+.1f} 至 {change.max():+.1f} dB")
        if treble_stats:
            band = f"高频 {treble[0] / 1000:g}–{treble[-1] / 1000:g} kHz"
            if regional:
                old, new = np.sqrt(np.mean(treble_stats, axis=0))
                summary.append(f"{band} · {old:.2f} → {new:.2f} dB RMS")
            else:
                summary.extend((band, *treble_details))
        else:
            summary.append("高频有效测量不足。检查扫频终点、校准范围和录音底噪。")
        if regional or len({values for _, values in measurements}) == 1:
            old, new = np.sqrt(np.mean(np.square([values for _, values in measurements]), axis=0))
            label = "区域目标偏差" if regional else "目标偏差"
            metrics = f"{label}　{old:.2f} → {new:.2f} dB RMS"
        else:
            metrics = "目标偏差（dB RMS）\n" + "\n".join(f"{label}　{old:.2f} → {new:.2f}" for label, (old, new) in measurements)
        if treble_limits:
            metrics += f"\n高频 EQ　{min(treble_limits):+.1f} 至 {max(treble_limits):+.1f} dB"
        self.lbl_plan_metrics.setText(metrics)
        self.lbl_tuning_diagnostics.setText(self.lbl_tuning_diagnostics.text() + "\n" + "\n".join(summary))

    def _display_eq(self, f, tone, band, quality_ok, filters=(), manual_filters=(), fs=48000, *, spectral_filters=()):
        anchors = [value for value in band if 20 <= value <= 20000]
        centers, _ = dsp.graphic_points(f, tone, int(self.cb_points.currentData() or 61))
        centers = np.unique(np.round(np.r_[centers, anchors], 3))
        log_f = np.log(np.maximum(f, 1e-9))
        gains = np.round(np.interp(np.log(centers), log_f, tone), 1)
        gains[(centers <= round(band[0], 3)) | (centers >= round(band[1], 3))] = 0
        # 将导出的频点作为统一依据，试听、预估与 APO 配置使用同一条曲线。
        x, y = self._preview_stereo_position()
        elevation = tuning.elevation_filters(y)
        audition_filters = [*filters, *spectral_filters, *manual_filters]
        full = [*audition_filters, *elevation]
        graphic_gain = np.interp(log_f, np.log(centers), gains)
        delay_ms, trim_db, polarity = self._channel_alignment()
        balance = tuple(a + b for a, b in zip(tuning.stereo_balance_db(x), trim_db, strict=True))
        channel_corr = [graphic_gain + tuning.combined_response(f, full, fs, name) + offset
                        for name, offset in zip(("L", "R"), balance, strict=True)]
        scoped = any(balance) or any(filt.channel != "all" for filt in full)
        corr = dsp.mean_power_db(channel_corr) if scoped else channel_corr[0]
        graphic = None
        if np.any(gains):
            graphic = dsp.graphic_eq_text(centers, gains)
        elif not audition_filters and not any(trim_db):
            graphic = apo.NEUTRAL_GRAPHIC_EQ
        lines = tuning.apo_filter_lines(audition_filters, graphic)
        if any(trim_db) or polarity != (1, 1) or any(delay_ms):
            if not lines or lines[0] != "Channel: all":
                lines.insert(0, "Channel: all")
            if any(trim_db) or polarity != (1, 1):
                lines.insert(1, tuning.balance_apo_line(trim_db, polarity))
            lines.extend(tuning.delay_apo_lines(delay_ms))
        base_preamp = tuning.required_preamp(centers, gains, audition_filters, fs)
        text, preamp = tuning.with_spatial_position("\n".join(lines), base_preamp, (x, y), fs)
        self.current_eq = {
            "text": text,
            "preamp": preamp,
            "centers": centers,
            "gains": gains,
            "filters": full,
            "audition_filters": audition_filters,
            "room_filters": filters,
            "spectral_filters": spectral_filters,
            "f": f,
            "corr": corr,
            "channel_corr": channel_corr,
            "balance_db": balance,
            "delay_ms": delay_ms,
            "trim_db": trim_db,
            "polarity": polarity,
            "quality_ok": quality_ok,
        }
        self.plot_corr.set_data(f, corr, channels=channel_corr if scoped else ())
        self.txt_eq.setPlainText(f"Preamp: {preamp:.1f} dB\n{text}")
        self.lbl_preamp.setText(f"前置增益 {preamp:.1f} dB · 按整套 EQ 的峰值留出余量")
        self._enable_audition_modes()

    def _save_ref(self):
        if self._response_snapshot is None:
            return
        self.ref_data = self._response_snapshot.copy()
        self.plot_resp.set_ref(self.ref_data["f"], self.ref_data["db"])
        self.lbl_ref.setText(f"参考 · {self.ref_data['name']}")
        self.btn_clear_ref.setEnabled(True)

    def _clear_ref(self):
        self.ref_data = None
        self.plot_resp.set_ref(None, None)
        self.lbl_ref.setText("")
        self.btn_clear_ref.setEnabled(False)

    def _can_export(self):
        return bool(self.current_eq and self.current_eq.get("quality_ok", True)
                    and not (self.measurement and self.measurement.get("demo")))

    def _copy_eq(self):
        if self._update_timer.isActive():
            self._recompute_pending()
        if not self._can_export():
            return
        QApplication.clipboard().setText(f"Preamp: {self.current_eq['preamp']:.1f} dB\n{self.current_eq['text']}")
        self.statusBar().showMessage("配置已复制到剪贴板", 3000)

    # ---------------------------------------------------------------- RTA

    def _toggle_rta(self):
        if self._measuring:
            return
        if self.rta_stream is not None:
            self._stop_rta()
            return
        inp = self._sel_in()
        if inp is None:
            QMessageBox.warning(self, "提示", "请先选择输入（麦克风）设备。")
            return
        try:
            self.rta_stream = audio.RtaStream(inp)
            self.rta_stream.start()
        except Exception as exc:  # noqa: BLE001
            self.rta_stream = None
            QMessageBox.warning(self, "实时频谱", f"无法打开麦克风：{exc}")
            return
        self.rta_peak = None
        self.rta_timer.start()
        self.btn_rta.setText("停止监测")
        self.statusBar().showMessage("实时频谱运行中")

    def _stop_rta(self):
        if self.rta_stream is not None:
            try:
                self.rta_stream.stop()
            except Exception:
                pass
            self.rta_stream = None
        self.rta_timer.stop()
        self.btn_rta.setText("开始监测")

    def _on_peak_toggled(self, checked: bool):
        if not checked:
            self.rta_peak = None

    def _rta_tick(self):
        if self.rta_stream is None:
            return
        x = self.rta_stream.snapshot()
        fs = self.rta_stream.fs
        n = min(len(x), 131072)
        x = x[-n:].astype(np.float64)
        window = np.hanning(n)
        spectrum = np.abs(np.fft.rfft(x * window))
        f = np.fft.rfftfreq(n, 1 / fs)
        scaled = spectrum * (2.0 / n)
        db = dsp.smooth_db(f, scaled, 6)
        sel = (f >= 20) & (f <= 20000)
        f_sel, db_sel = f[sel], db[sel]
        rms = float(np.sqrt(np.mean(x**2)))
        self.lbl_rta_level.setText(f"电平 {20 * np.log10(rms + 1e-12):.1f} dBFS")
        if self.chk_peak.isChecked():
            if self.rta_peak is None:
                self.rta_peak = db_sel
            else:
                self.rta_peak = np.maximum(self.rta_peak, db_sel)
            self.plot_rta.set_data(f_sel, db_sel, self.rta_peak)
        else:
            self.plot_rta.set_data(f_sel, db_sel, None)

    # ---------------------------------------------------------------- A/B 试听

    def _open_audio(self):
        start_dir = os.path.expanduser("~/Music")
        path, _ = QFileDialog.getOpenFileName(
            self,
            "选择音频文件",
            start_dir if os.path.isdir(start_dir) else os.path.expanduser("~"),
            "音频文件 (*.wav *.flac *.mp3 *.ogg *.aif *.aiff)",
        )
        if not path:
            return
        try:
            data, fs = sf.read(path, always_2d=False, dtype="float32")
        except Exception as exc:  # noqa: BLE001
            QMessageBox.warning(self, "试听", f"无法读取该音频文件：{exc}")
            return
        if not data.size or not np.all(np.isfinite(data)):
            QMessageBox.warning(self, "无法试听", "音频为空或含无效采样，请换一个文件。")
            return
        if data.ndim > 1:
            data = data[:, :2]
        self._blind_result = None
        self.audition_source = {
            "kind": "file",
            "id": f"file:{path}",
            "data": np.asarray(data, dtype=np.float32),
            "fs": int(fs),
            "label": os.path.basename(path),
            "loop": False,
        }
        self.chk_loop.setChecked(False)
        minutes = len(data) / fs / 60
        self.lbl_file.setText(
            f"{os.path.basename(path)}　|　{minutes:.1f} 分钟　|　{fs} Hz　|　"
            "播放时以选中输出设备的采样率自动转换"
        )
        self._update_source_ui()
        self.statusBar().showMessage("音频已加载，可进行 A/B 试听")

    def _load_test_signal(self):
        kind = self.cb_signal.currentData()
        fs_out = self._output_samplerate()
        duration = 10.0
        try:
            data = dsp.test_signal(
                kind, fs_out, duration=duration, freq=self.spin_sine.value()
            )
        except Exception as exc:  # noqa: BLE001
            QMessageBox.warning(self, "测试信号", f"生成失败：{exc}")
            return
        name = self.cb_signal.currentText()
        if kind == "sine":
            name = f"正弦波 {self.spin_sine.value():g} Hz"
        self._blind_result = None
        self.audition_source = {
            "kind": "signal",
            "id": f"signal:{kind}:{self.spin_sine.value():g}:{fs_out}",
            "data": data,
            "fs": int(fs_out),
            "label": name,
            "loop": True,
        }
        self.chk_loop.setChecked(True)
        self.lbl_file.setText(f"测试信号：{name}　|　{duration:.0f} 秒（循环播放）")
        self._update_source_ui()
        self.statusBar().showMessage("测试信号已载入，可 A/B 对比", 4000)

    def _update_source_ui(self):
        self._stop_play()
        self._play_cache.clear()
        has_source = self.audition_source is not None
        self.btn_stop.setEnabled(self.play_worker is not None and self.play_worker.isRunning())
        samples = self.audition_source["data"] if has_source else None
        self.audition_waveform.set_audio(samples)
        self.slider_pos.setValue(0)
        if has_source:
            total = len(samples) / self.audition_source["fs"]
            self.lbl_time.setText(f"00:00 / {self._fmt_time(total)}")

    @staticmethod
    def _fmt_time(seconds: float) -> str:
        seconds = max(0, int(seconds))
        return f"{seconds // 60:02d}:{seconds % 60:02d}"

    def _output_samplerate(self) -> int:
        spec = self._sel_out_spec()
        idx = audio.resolve_device(spec, "output") if spec else None
        if idx is None:
            idx = self._sel_out()
        if idx is None:
            try:
                default_out, _ = audio.default_pair()
                if default_out is not None:
                    return int(audio.device_samplerate(default_out))
                return 48000
            except Exception:
                return 48000
        try:
            return int(audio.device_samplerate(idx))
        except Exception:
            return 48000

    def _play(self, use_eq: bool | str):
        if self._measuring or self.audition_source is None:
            return
        self._update_apo_status()
        if self._apo_state.get("enabled"):
            QMessageBox.information(
                self, "试听对比", "请先点试听区的「旁路 AutoEQ 系统 EQ」，再开始试听。"
            )
            return
        if self._update_timer.isActive():
            self._recompute_pending()
        if use_eq and self.current_eq and not self.current_eq.get("quality_ok", True):
            QMessageBox.warning(self, "请先重新测量", "当前测量电平或校正范围异常，不适合生成试听校正。")
            return
        if use_eq == "room" and not (self.current_eq and self.current_eq["room_filters"]):
            return
        if self.prepare_worker is not None and self.prepare_worker.isRunning():
            self.statusBar().showMessage("音频仍在准备中，请稍后重试。")
            return
        source = self.audition_source
        spec = self._sel_out_spec()
        device_idx = audio.resolve_device(spec, "output") if spec else None
        if device_idx is None:
            QMessageBox.warning(self, "试听", "所选输出设备已不可用，请刷新并重新选择。")
            return
        fs_out = self._output_samplerate()
        stereo = spec.get("channels", 2) >= 2
        fir = None
        render_kernel = None
        filters = ()
        room_filters = ()
        graphic_key = ()
        if self.current_eq and self.current_eq.get("quality_ok", True):
            filters = self.current_eq.get("audition_filters", self.current_eq["filters"])
            room_filters = self.current_eq["room_filters"]
            if not stereo:
                scoped_full = any(p.channel != "all" for p in filters) or any(self._preview_stereo_position())
                scoped_room = any(p.channel != "all" for p in room_filters)
                if (use_eq is True and scoped_full) or (use_eq == "room" and scoped_room):
                    QMessageBox.information(self, "需要立体声输出", "当前方案包含左右声道独立调整，请换成立体声输出。")
                    return
                if scoped_full:
                    filters = ()
                if scoped_room:
                    room_filters = ()
            centers, gains = self.current_eq["centers"], self.current_eq["gains"]
            if self._fir_mode != "standard" and stereo and not self.chk_spatial_experiment.isChecked():
                render_kernel = self._fir_mode
                graphic_key = (self._fir_mode, tuple(filters), tuple(centers), tuple(gains))
                filters = ()
            elif np.any(gains):
                graphic_key = (tuple(centers), tuple(gains))
                render_kernel = "standard"
        delay_ms, trim_db, polarity = self._channel_alignment()
        key = (
            source["id"],
            int(fs_out),
            device_idx,
            stereo,
            graphic_key,
            tuple(filters),
            tuple(room_filters),
            delay_ms, trim_db, polarity,
        )
        cached = self._play_cache.get(key)
        fraction = self.slider_pos.value() / 1000
        start_frame = round(fraction * len(source["data"]) * fs_out / source["fs"]) if fraction < 1 else 0
        if cached is not None:
            self._start_playback(cached[use_eq], fs_out, device_idx, use_eq=use_eq, start_frame=start_frame)
            return
        if render_kernel:
            try:
                fir = (acoustics.design(self.current_eq, fs_out, self._fir_mode)
                       if render_kernel != "standard" else dsp.graphic_eq_fir(centers, gains, fs_out))
            except ValueError as exc:
                QMessageBox.warning(self, "卷积试听", str(exc))
                return
        self._stop_play_worker()
        self._prepare_token += 1
        token = self._prepare_token
        self.statusBar().showMessage("正在准备音频并匹配试听响度…")
        self.btn_play_a.setEnabled(False)
        self.btn_play_room.setEnabled(False)
        self.btn_play_b.setEnabled(False)
        self.btn_blind.setEnabled(False)
        self.btn_spatial_play.setEnabled(False)
        self.btn_spatial_stop.setEnabled(True)
        data = source["data"]
        if not stereo and data.ndim == 2:
            data = np.mean(data, axis=1)
        worker = PrepareWorker(
            data, source["fs"], fs_out, fir, self, filters=filters,
            perceptual=source.get("kind") == "file", room_filters=room_filters, force_stereo=stereo,
            delay_ms=delay_ms, trim_db=trim_db, polarity=polarity,
        )
        self.prepare_worker = worker
        worker.ready.connect(lambda data: self._on_prepared(key, data, fs_out, device_idx, use_eq, token, start_frame))
        worker.failed.connect(lambda message: self._on_play_failed(message) if token == self._prepare_token else None)
        worker.finished.connect(self._on_prepare_finished)
        worker.start()

    def _on_prepare_finished(self):
        worker = self.sender()
        if self.prepare_worker is worker:
            self.prepare_worker = None
        worker.deleteLater()

    def _on_prepared(self, key, data, fs_out: int, device_idx, use_eq, token, start_frame):
        if token != self._prepare_token:
            return
        self._play_cache.clear()  # 只缓存最近一条，避免占内存
        self._play_cache[key] = data
        self._start_playback(data[use_eq], fs_out, device_idx, use_eq=use_eq, start_frame=start_frame)

    def _start_playback(self, data, fs_out: int, device_idx, use_eq=False, start_frame=0):
        self.btn_play_a.setChecked(use_eq is False and not self._blind_comparison)
        self.btn_play_b.setChecked(use_eq is True and not self._blind_comparison)
        self.btn_play_room.setChecked(use_eq == "room")
        x, y = self._preview_stereo_position() if use_eq is True else (0, 0)
        balance = tuning.stereo_balance_db(x)
        stereo_gains = tuple(10 ** (db / 20) for db in balance)
        current = self.play_worker
        if current is not None and current.isRunning() and current.fs == fs_out and current.device == device_idx:
            current.loop = self.chk_loop.isChecked()
            if current.switch_data(data, stereo_gains, y):
                name = {False: "原声 A", "room": "仅低频校正", True: "完整方案 B"}[use_eq]
                self.statusBar().showMessage("盲听中" if self._blind_comparison else f"正在试听 · {name}")
                return
        self._stop_play_worker()
        if self.play_worker is not None and self.play_worker.isRunning():
            self.statusBar().showMessage("正在停止上一段音频，请稍后重试。")
            return
        spec = self._sel_out_spec()
        if spec:
            device_idx = audio.resolve_device(spec, "output")
            if device_idx is None:
                self._on_play_failed("所选音箱已断开。请刷新设备列表并重新选择。")
                return
        worker = PlayWorker(
            data,
            fs_out,
            device=device_idx,
            loop=self.chk_loop.isChecked(),
            start_frame=start_frame,
            parent=self,
            stereo_gains=stereo_gains,
            elevation=y,
        )
        self.play_worker = worker
        worker.play_done.connect(lambda: self._on_play_done() if self.play_worker is worker else None)
        worker.play_error.connect(lambda message: self._on_play_failed(message) if self.play_worker is worker else None)
        worker.finished.connect(self._on_play_finished)
        self._enable_audition_modes()
        self.btn_stop.setEnabled(True)
        self.btn_spatial_stop.setEnabled(True)
        self.btn_open_audio.setEnabled(False)
        self.play_timer.start()
        worker.start()

    def _on_play_finished(self):
        worker = self.sender()
        if self.play_worker is worker:
            self.play_worker = None
        worker.deleteLater()

    def _stop_play(self):
        self._prepare_token += 1
        self._stop_play_worker()
        self._on_play_done()

    def _stop_play_worker(self):
        if self.play_worker is not None and self.play_worker.isRunning():
            self.play_worker.stop()
            self.play_worker.wait(1500)
            if self.play_worker.isRunning():
                return
        self.play_worker = None
        self.play_timer.stop()

    def _enable_audition_modes(self):
        output = self._sel_out_spec()
        has_source = (output is not None and self.audition_source is not None and not self._measuring
                      and not self._eq_busy and self._restore_eq is None and not self._apo_state.get("enabled"))
        stereo = bool(output and output.get("channels", 2) >= 2)
        eq = self.current_eq or {}
        filters = eq.get("filters", ())
        room = eq.get("room_filters", ())
        delay, trim, polarity = self._channel_alignment()
        aligned = bool(any(delay) or any(trim) or polarity != (1, 1))
        stereo_only = aligned or any(p.channel != "all" for p in filters) or any(self._preview_stereo_position())
        can_play_b = has_source and eq.get("quality_ok", True) and (
            bool(filters or np.any(eq.get("gains", ()))) or aligned or (stereo and self.chk_spatial_experiment.isChecked())
        )
        self.btn_play_a.setEnabled(has_source)
        self.btn_play_b.setEnabled(can_play_b and (stereo or not stereo_only))
        self.btn_blind.setEnabled(self.btn_play_b.isEnabled() and not self._apo_state.get("enabled"))
        self.btn_spatial_play.setEnabled(self.btn_play_b.isEnabled())
        self.btn_play_b.setToolTip("当前方案需要立体声输出。" if stereo_only and not stereo
                                   else "播放当前预览的完整 EQ 方案。")
        self.btn_play_room.setEnabled(has_source and eq.get("quality_ok", True)
                                      and bool(room) and (stereo or all(p.channel == "all" for p in room)))

    def _on_play_done(self):
        self.play_timer.stop()
        self._enable_audition_modes()
        self.btn_play_a.setChecked(False)
        self.btn_play_room.setChecked(False)
        self.btn_play_b.setChecked(False)
        self.btn_stop.setEnabled(False)
        self.btn_spatial_stop.setEnabled(False)
        self.btn_open_audio.setEnabled(True)

    def _on_play_failed(self, message: str):
        self._on_play_done()
        self.statusBar().showMessage(f"播放失败：{message}")
        QMessageBox.warning(self, "播放失败", message)

    def _on_seek_start(self):
        self._seeking = True

    def _on_seek_end(self):
        self._seeking = False
        self._on_seek_action()

    def _on_seek_action(self, *_):
        if self._seeking:
            return
        worker = self.play_worker
        if worker is None or not worker.isRunning():
            return
        frame = int(self.slider_pos.sliderPosition() / 1000 * max(worker.total() - 1, 0))
        worker.seek(frame)

    def _show_playback_position(self, value):
        self.audition_waveform.set_position(value)
        if self.audition_source is not None:
            total = len(self.audition_source["data"]) / self.audition_source["fs"]
            self.lbl_time.setText(f"{self._fmt_time(total * value / 1000)} / {self._fmt_time(total)}")

    def _tick_playback(self):
        worker = self.play_worker
        if worker is None or not worker.isRunning():
            return
        total = max(worker.total(), 1)
        pos = worker.position()
        if not self._seeking:
            self.slider_pos.setValue(int(1000.0 * pos / total))

    # ---------------------------------------------------------------- Equalizer APO

    def _update_apo_status(self):
        self._apo_state = apo.read_state()
        self._refresh_apo_ui()

    def _current_output_endpoint(self):
        spec = self._sel_out_spec()
        return apo.match_endpoint(spec["name"]) if spec else None

    def _verification_issue(self, endpoint):
        if not self.measure_points or not self.measurement or self.measurement.get("demo"):
            return "请先测量同一音箱的主听位，再应用并复测。"
        if self.measurement.get("setup") != self._measurement_setup():
            return "请恢复主听位测量时使用的设备和扫频设置，或重新测量主听位。"
        eq = self._apo_state.get("eq")
        if eq and self.measurement.get("channels") != 2 and (
            any(tuning.parse_balance_db(eq["text"]))
            or any(tuning.parse_delay_ms(eq["text"]))
            or tuning.parse_polarity(eq["text"]) != (1, 1)
            or any(filt.channel != "all" for filt in tuning.parse_filters(eq["text"]))
        ):
            return "分声道 EQ 需要左右分别扫频的主听位基准。"
        if not endpoint or not endpoint.get("eapo"):
            return "当前音箱的 Equalizer APO 挂载尚未确认。"
        return ""

    def _system_apply_issue(self):
        if self.measurement and self.measurement.get("demo"):
            return "演示数据仅供预览与试听。请测量实际设备后再应用。"
        if not self.current_eq or not self.current_eq.get("quality_ok", True):
            return "请先设置 EQ，或取得有效测量。"
        spec = self._sel_out_spec()
        if spec and spec.get("channels", 2) < 2 and (
            any(self._preview_stereo_position())
            or any(self.current_eq.get("delay_ms", ()))
            or any(self.current_eq.get("trim_db", ()))
            or self.current_eq.get("polarity", (1, 1)) != (1, 1)
            or any(filt.channel != "all" for filt in self.current_eq.get("filters", ()))
        ):
            return "声像方向和分声道滤波需要立体声输出。"
        setup = (self.measurement or {}).get("setup")
        if setup and setup[0] != self._measurement_setup()[0]:
            return "当前设备和测量时不同。请换回原设备，或重新测量。"
        if not self._apo_state.get("installed"):
            return "请先安装 Equalizer APO。"
        endpoint = self._current_output_endpoint()
        if not endpoint or not endpoint.get("eapo"):
            return "请挂载当前选中的音箱，并刷新接入状态。"
        if not apo.helper_ready(self._apo_state.get("path")):
            return "请先完成「授权系统接入」。"
        return ""

    def _refresh_apo_ui(self):
        st = self._apo_state
        spec = self._sel_out_spec()
        stereo = not spec or spec.get("channels", 2) >= 2
        spatial_editable = not self._measuring and self._restore_eq is None
        spatial_checked = self.chk_spatial_experiment.isChecked()
        self.chk_spatial_experiment.setEnabled(spatial_editable and (bool(spec and stereo) or spatial_checked))
        self.stereo_pad.setEnabled(spatial_editable and bool(spec and stereo and spatial_checked))
        self.btn_center_stereo.setEnabled(spatial_editable and any(self.stereo_pad.position()))
        installed = bool(st.get("installed"))
        attached = int(st.get("attached") or 0)
        enabled = bool(st.get("enabled"))
        saved = st.get("eq")
        ready = installed and apo.helper_ready(st.get("path"))
        endpoint = self._current_output_endpoint() if installed else None
        mounted = bool(endpoint and endpoint.get("eapo"))

        status = "系统 EQ 已停用" if saved else "系统 EQ 未配置"
        if enabled:
            status = "●  系统 EQ 已启用" if mounted else "系统 EQ 已启用 · 输出待确认"
        self.eq_badge.setText(status)
        state = "on" if enabled and mounted else "off"
        if self.eq_badge.property("state") != state:
            self.eq_badge.setProperty("state", state)
            self.eq_badge.style().unpolish(self.eq_badge)
            self.eq_badge.style().polish(self.eq_badge)

        if not installed:
            lines = ["系统 EQ 需要 Equalizer APO。试听和测量可直接使用。"]
        elif not mounted:
            lines = ["当前音箱的挂载尚未确认。打开「挂载输出设备」并勾选实际用来播放的设备。"]
        else:
            lines = ["当前音箱已挂载。" if ready else "当前音箱已挂载。请完成一次系统接入授权。"]
        if attached > 1:
            lines.append(f"已挂载 {attached} 个输出。当前配置可能同时影响这些输出。")
        apply_issue = self._system_apply_issue()
        matches = bool(self.current_eq and saved and
                       (self.current_eq["text"], self.current_eq["preamp"]) == (saved["text"], saved["preamp"]))
        if self.measurement and self.measurement.get("demo"):
            lines.append("当前显示演示数据。")
        elif self.current_eq and saved and not matches:
            lines.append("当前预览有未应用的调整。")
        self.lbl_apo.setText("\n".join(lines))

        available = not self._eq_busy and not self._measuring and self._restore_eq is None
        alignment_point = self._alignment_measurement()
        arrival = alignment_point.get("arrival_difference_ms")
        self.alignment_panel.setEnabled(bool(spec and stereo and available))
        self.btn_measured_alignment.setEnabled(arrival is not None)
        self.btn_match_stereo_level.setEnabled(
            alignment_point.get("channel_db") is not None
            and min(2000, alignment_point.get("f1", 0)) > max(300, alignment_point.get("f0", 0))
        )
        if arrival is not None:
            alignment_status = f"主听位实测右减左 {arrival:+.2f} ms。"
        elif alignment_point:
            alignment_status = "当前记录缺少稳定的时差读数。可重测主听位或按距离对齐。"
        else:
            alignment_status = "分别扫频左右声道可测时差。也可按距离对齐。"
        if self._verification_matches_preview() and self.verify_curve.get("arrival_difference_ms") is not None:
            alignment_status += f" 应用后右减左 {self.verify_curve['arrival_difference_ms']:+.2f} ms。"
        self.lbl_alignment.setText(alignment_status)
        self.btn_install.setVisible(not installed)
        self.btn_selector.setVisible(installed)
        self.btn_selector.setEnabled(available)
        self.btn_setup.setVisible(installed and not ready)
        self.btn_setup.setEnabled(available and mounted)
        self.btn_recheck.setEnabled(available)
        already_applied = bool(matches and enabled and mounted and not apply_issue)
        self.btn_apply.setText("已应用到系统" if already_applied else "应用到系统")
        self.btn_apply.setEnabled(available and not apply_issue and not already_applied)
        self.btn_apply.setToolTip(apply_issue or ("当前方案已在系统中生效。" if already_applied
                                                 else "把当前预览曲线写入系统 EQ。"))
        self.btn_toggle.setEnabled(bool(saved) and ready and available and (enabled or mounted))
        self.btn_audition_bypass_system.setVisible(enabled)
        self.btn_audition_bypass_system.setEnabled(bool(saved) and ready and available)
        if not spec:
            audition_hint = "请先在下方选择播放用的音箱。"
        elif enabled:
            audition_hint = ("先旁路 AutoEQ 系统 EQ，以免试听时重复校正。" if ready
                             else "请先完成系统接入，再旁路 AutoEQ 系统 EQ。")
        else:
            audition_hint = "三种试听可在同一播放位置切换。音乐匹配响度，测试信号匹配 RMS。"
        if self._fir_mode != "standard":
            mode = lab.PHASES[self._fir_mode] + " FIR" if stereo and not spatial_checked else "标准 · 当前输出或声像设置不支持 FIR"
            audition_hint = f"B 试听 · {mode}　系统 EQ 仍用标准方案。 " + audition_hint
        self.lbl_audition_hint.setText(audition_hint)
        system_spatial = bool(spec and stereo and ready and mounted)
        self.btn_spatial_system.setVisible(system_spatial and not enabled)
        self.btn_spatial_system.setEnabled(available)
        if not spec or not stereo:
            spatial_hint = "请先选择立体声音箱。"
        elif system_spatial and enabled:
            spatial_hint = ("播放音乐时拖动圆点，系统输出会实时跟随。关闭声像实验可恢复当前系统 EQ 的原声像。"
                            if spatial_checked else "开启声像实验后，可实时调整系统播放的声像。")
            if attached > 1:
                spatial_hint += f" 当前配置影响 {attached} 个已挂载的输出。"
        elif system_spatial:
            spatial_hint = "点「启用系统实时声像」可边听其他播放器边拖动。系统 EQ 停用时可在完整方案 B 中试听。"
        else:
            spatial_hint = "在 A/B 页载入音频，播放 B 后可实时拖动。左右调整声像，上下模拟高度。"
        self.lbl_spatial_hint.setText(spatial_hint)
        self._enable_audition_modes()
        self.btn_work_measure.setEnabled(self.cb_out.count() > 0 and bool(self.cb_in.count() or self.mobile.spec) and available)
        self.btn_mobile.setEnabled(bool(self.mobile.spec) or available)
        self.btn_check_level.setEnabled(self.btn_work_measure.isEnabled())
        self.chk_guide.setEnabled(available)
        self.btn_pro.setEnabled(available)
        self.btn_save_project.setEnabled(available and bool(self.measurement))
        self.btn_load_project.setEnabled(available and not self.mobile.spec)
        self.btn_load_project.setToolTip("请断开手机后再载入其他工程。" if self.mobile.spec else "")
        self.btn_profile.setEnabled(available)
        self.btn_lab.setEnabled(available)
        for button in (self.btn_curve, self.btn_graph_eq, self.btn_diagnosis):
            button.setEnabled(available and bool(self.measurement))
        self.btn_curve.setText("自定义目标" if self._target_nodes else "目标曲线")
        self.btn_archive.setEnabled(available and bool(self.measurement))
        self.btn_compare.setEnabled(available and bool(self.measurement))
        setup = self._measurement_setup()
        setup_matches = bool(self.measure_points and self.measurement.get("setup") == setup)
        if self._last_level_setup is not None and self._last_level_setup != setup:
            self._last_level_setup = None
            self._level_check_passed = False
            self._show_level_check_status("")
        self.btn_check_level.setText("重查电平" if self._last_level_setup is not None else "检查电平")
        self.chk_stereo_measure.setEnabled(not self._measuring and stereo)
        self.chk_stereo_measure.setText("依次测量左、右声道" if stereo else "单声道输出 · 只扫频一次")
        self.btn_repeat_main.setEnabled(self.btn_work_measure.isEnabled() and setup_matches)
        self.btn_repeat_main.setVisible(setup_matches)
        self.btn_work_add.setEnabled(
            self.btn_work_measure.isEnabled() and setup_matches and len(self.measure_points) < len(MEASUREMENT_POINTS)
        )
        self.btn_toggle.setText("停用系统 EQ" if enabled else "启用已保存 EQ")
        has_eq = self._can_export()
        self.btn_export.setEnabled(has_eq)
        self.btn_copy.setEnabled(has_eq)
        verify_issue = self._verification_issue(endpoint)
        self.btn_work_verify.setEnabled(available and enabled and bool(saved) and not verify_issue)
        self.btn_work_verify.setToolTip(verify_issue or "保持系统 EQ 开启，在主听位和原始测量对比。")
        completed = len(self.measure_points)
        demo_loaded = bool(self.measurement and self.measurement.get("demo"))
        auto_issue = self._auto_tune_issue(single_position=0 < completed < 3)
        self.btn_auto_tune.setEnabled(available and not auto_issue)
        self.btn_auto_tune.setToolTip(auto_issue or "根据频响生成校正设置，可试听或继续手动微调。")
        self.btn_auto_tune.setText("仅主听位调音" if 0 < completed < 3 and not demo_loaded else "一键智能调音")
        self.btn_restore_suggestion.setEnabled(available)
        self.btn_smart_reset.setEnabled(available and self._auto_plan is not None)
        self._update_tuning_panel()
        if auto_issue:
            auto_text = auto_issue
        elif self._auto_plan is None:
            if demo_loaded:
                auto_text = "演示频响可生成目标与 EQ 预览。"
            elif completed < 3:
                auto_text = "可根据主听位生成全频方案。"
            else:
                auto_text = "根据有效测点生成目标曲线，以及低频和中高频校正。"
        else:
            plan = self._auto_plan
            count_text = "演示" if demo_loaded else "仅主听位" if plan.single_position else f"{completed} 点"
            if demo_loaded:
                room_text = "演示目标"
            elif plan.room_strength:
                high = min(plan.high_hz, plan.tone_high_hz)
                room_text = f"低频校正 {plan.low_hz}–{high:g} Hz，滤波增益 {plan.room_strength}%"
            else:
                room_text = "建议保留当前低频"
            auto_text = (
                f"智能建议 · {count_text} · {room_text}。\n"
                f"目标 {plan.tilt:+.1f} dB/oct · 低频目标 {plan.bass:+.1f} dB · "
                f"{plan.treble_start_hz / 1000:g} kHz 起降。\n"
                f"{self._spectral_summary()}"
            )
        self.lbl_auto_plan.setText(auto_text)
        single_plan = self._auto_plan is not None and self._auto_plan.single_position
        note = "本方案针对主听位。" if single_plan else f"本方案按 {completed} 个测点等权拟合听音区域。"
        delay_ms = (self.current_eq or {}).get("delay_ms", (0, 0))
        if any(delay_ms):
            note += f" 延迟 左 {delay_ms[0]:.2f} ms · 右 {delay_ms[1]:.2f} ms。"
        if self.mic_calibration is None:
            note += " 麦克风未校准，测量会包含麦克风自身的频响。"
        self.lbl_single_fit_note.setText(note)
        self.lbl_single_fit_note.setVisible(self._auto_plan is not None and completed > 0)
        self.btn_work_demo.setText("退出演示" if demo_loaded else "加载演示")
        self.btn_work_demo.setEnabled(available and (not self.measurement or demo_loaded))
        self.btn_work_demo.setToolTip("已有实测数据，测量结果在本次运行中保留。" if self.measurement and not demo_loaded
                                      else "演示曲线仅用于预览和试听。")
        self.btn_single_tune.setVisible(completed > 0 and not demo_loaded)
        self.btn_single_tune.setEnabled(available and not self._auto_tune_issue(single_position=True))
        self.btn_single_tune.setToolTip("按主听位实测全频补谷和削峰。生成后可试听和应用。")
        self.btn_work_measure.setText("重测主听位" if completed else "测主听位")
        label = MEASUREMENT_POINTS[completed][0] if 0 < completed < len(MEASUREMENT_POINTS) else None
        next_button = f"测{label}" if label else "添加测点"
        self.btn_work_add.setText(next_button)
        has_measurement = self.measurement is not None
        self.btn_work_response.setText("查看频响与 EQ" if has_measurement else "查看目标曲线")
        self.btn_work_response.setEnabled(True)
        self.btn_try_room.setEnabled(bool(self._room_filters) and available)
        self.btn_reset_room.setEnabled(self.slider_strength.value() != 0 and available)
        self._update_measurement_guide()
        self._update_workflow(available, installed, mounted, ready, enabled, saved, apply_issue, verify_issue)

    def _update_workflow(self, available, installed, mounted, ready, enabled, saved, apply_issue, verify_issue):
        preview = self._preview_review_key()
        saved_key = (saved["text"], saved["preamp"]) if saved else None
        same_as_saved = bool(preview and preview[2:] == saved_key)
        verify = self.verify_curve
        verify_key = (verify.get("applied_eq_text"), verify.get("applied_preamp_db")) if verify else None
        reviewed = preview is not None and preview == self._reviewed_preview
        applied = same_as_saved and enabled and mounted
        verified = applied and verify_key == saved_key and not verify.get("historical")
        evidence = verify.get("evidence") if verified else None
        if evidence and verify.get("target_snapshot") != review.snapshot(self):
            evidence = None
        if verified:
            phase = evidence.status if evidence else "已应用并复测"
        elif applied:
            phase = "已启用 · 待复测"
        elif same_as_saved:
            phase = "已保存 · 待启用"
        elif self.measurement and self.measurement.get("demo"):
            phase = "演示"
        elif self._auto_plan is not None:
            phase = "单点全频预览" if self._auto_plan.single_position else "多点预览"
        else:
            phase = "已有测量" if self.measurement else "待测量"
        self.lbl_plan_phase.setText(phase)
        self.btn_work_verify_result.setEnabled(bool(verify))
        self.btn_work_verify_result.setText("查看复测对照" if not verify or self._verification_matches_preview()
                                           else "查看上次复测")

        if applied:
            apply_status = "当前方案已写入并启用。可用右上角的「停用系统 EQ」恢复原声。"
        elif same_as_saved and not enabled:
            apply_status = "当前方案已保存，系统 EQ 处于停用状态。"
        else:
            apply_status = apply_issue or "已就绪。点击「应用到系统」写入当前预览。"
        self.lbl_work_apply_status.setText(apply_status)
        if verified:
            verify_status = evidence.label if evidence else "已完成复测，当前条件不足以判定。可查看复测对照。"
        elif self.btn_work_verify.isEnabled():
            verify_status = ("把麦克风放回主听位并保持原来的音量，然后复测。" if applied
                             else "复测会测量系统里正在生效的方案。若要验证当前预览，请先应用。")
        else:
            verify_status = verify_issue or "先启用已应用的系统 EQ，再到主听位复测。"
        eligible = bool(available and ready and evidence and evidence.matched and not verify_issue
                        and not self._system_spatial_timer.isActive() and not apply_issue
                        and self._auto_plan and self._auto_plan.single_position
                        and self._apo_state.get("attached") == 1 and not self.chk_spatial_experiment.isChecked())
        self.btn_refine.setEnabled(eligible)
        self.btn_refine.setToolTip("根据偏差试调一次，再扫频验证。"
                                   if eligible else "需要单点智能方案、单一挂载输出、关闭声像实验并复测相符。")
        self.btn_report.setEnabled(bool(available and verify and verify.get("summary")))
        self.btn_report.setToolTip("导出最近一次复测时的结果，不包含之后的修改。")
        self.lbl_work_verify_status.setText(verify_status)

        selected = self.measurement or {}
        points = len(self.measure_points)
        eq = self.current_eq or {}
        has_adjustment = bool(eq.get("filters") or np.any(eq.get("gains", ())) or any(eq.get("balance_db", ()))
                              or any(eq.get("delay_ms", ())) or eq.get("polarity", (1, 1)) != (1, 1))
        stage, button = "measure", None
        if not available:
            tip = "正在检查电平或测量。" if self._measuring else "正在更新系统 EQ。"
        elif selected.get("demo"):
            stage = "audition" if self._auto_plan is not None else "plan"
            button = self.btn_open_audition if stage == "audition" else self.btn_auto_tune
            tip = "演示模式。可查看方案、频响和试听效果。"
        elif not self.btn_work_measure.isEnabled():
            button = self.btn_refresh
            tip = "先在下方选择音箱和麦克风。设备列表为空时可刷新。"
        elif not points or selected.get("setup") != self._measurement_setup():
            button = self.btn_work_measure
            tip = ("设备或扫频设置已改变。恢复原设置，或重测主听位。"
                   if points else "把麦克风放到主听位的耳朵高度。"
                   if self._level_check_passed else "将麦克风放在主听位的耳朵高度。首次扫频前会自动检查电平。")
        elif points < 3 and self._auto_plan is None:
            stage, button = "plan", self.btn_auto_tune
            tip = "主听位测量完成，可以生成全频方案。"
        elif verified:
            stage, button = "apply", self.btn_work_verify_result
            tip = verify_status
        elif applied:
            stage = "apply"
            if self.btn_work_verify.isEnabled():
                button = self.btn_work_verify
                tip = "当前方案已启用。把麦克风放回主听位，复测实际变化。"
            else:
                button = self.btn_work_response
                tip = verify_issue
        elif self._auto_plan is None:
            stage, button = "plan", self.btn_auto_tune
            tip = "核心测点已完成。现在根据实测生成校正方案。"
        elif not has_adjustment:
            if enabled and mounted and self.btn_toggle.isEnabled():
                stage, button = "apply", self.btn_toggle
                tip = "当前建议保留原声。可停用之前应用的系统 EQ。"
            else:
                stage, button = "plan", self.btn_work_response
                tip = "当前建议保留原声。可查看实测频响和目标曲线。"
        elif not reviewed:
            stage, button = "audition", self.btn_open_audition
            tip = "用同一段音乐对比原声和完整方案。"
        else:
            stage = "apply"
            if same_as_saved and not enabled and self.btn_toggle.isEnabled():
                button = self.btn_toggle
            elif not installed:
                button = self.btn_install
            elif not mounted:
                button = self.btn_selector
            elif not ready and self.btn_setup.isEnabled():
                button = self.btn_setup
            else:
                button = self.btn_apply if not apply_issue else self.btn_work_system_settings
            tip = apply_status
        self.lbl_work_next.setText(tip)
        self.btn_work_next.setToolTip(tip)
        self._next_work_action = (stage, button) if button is not None and button.isEnabled() else None
        self.btn_work_next.setEnabled(self._next_work_action is not None)
        if self._next_work_action:
            self.btn_work_next.setText("前往 A/B 试听" if stage == "audition" else button.text())
        else:
            self.btn_work_next.setText("请稍候")
        self._show_workflow_actions()
        self.btn_work_demo.setVisible(not self.measurement or selected.get("demo", False))
        for name, step in self.workflow_steps.items():
            recommended = self._next_work_action is not None and name == stage
            if step.property("recommended") != recommended:
                step.setProperty("recommended", recommended)
                step.style().unpolish(step)
                step.style().polish(step)

    def _recheck_apo(self):
        apo.invalidate_cache()
        self._update_apo_status()
        self.statusBar().showMessage("已重新检测设备与配置状态", 4000)

    def _install_apo(self):
        if QDesktopServices.openUrl(QUrl(APO_DOWNLOAD)):
            self.statusBar().showMessage("已打开 Equalizer APO 官方下载页", 5000)
        else:
            QMessageBox.warning(self, "无法打开下载页", APO_DOWNLOAD)

    def _open_selector(self):
        selector = apo.find_device_selector()
        if not selector:
            QMessageBox.warning(self, "提示", "未找到 Equalizer APO 的设备选择器，请先完成安装。")
            return
        if apo.launch_external(selector):
            self.statusBar().showMessage("勾选实际使用的输出设备，回到 AutoEQ 后点「刷新接入状态」。", 15000)
        else:
            QMessageBox.warning(self, "提示", "无法启动设备选择器，请手动运行：\n" + selector)

    def _setup_helper(self):
        if self._eq_busy or self._measuring or self._restore_eq is not None:
            return
        config_path = apo.find_apo_config()
        if not config_path:
            QMessageBox.warning(self, "提示", "请先安装并挂载 Equalizer APO。")
            return
        self.btn_setup.setEnabled(False)
        self._eq_busy = True
        self._refresh_apo_ui()
        self.statusBar().showMessage("正在授权系统接入…")
        worker = HelperSetupWorker(config_path, self)
        self.setup_worker = worker
        worker.done.connect(self._on_setup_done)
        worker.start()

    def _on_setup_done(self, result: dict):
        self._eq_busy = False
        apo.invalidate_cache()
        self._update_apo_status()
        if result.get("ok"):
            QMessageBox.information(self, "设置完成", result.get("message", ""))
            self.statusBar().showMessage("首次设置完成", 5000)
        else:
            QMessageBox.warning(self, "设置未完成", result.get("message", ""))

    def _run_apply(self, enabled: bool, auto: bool = False, eq=None, *, restore_on_failure=False, expected_eq=None):
        eq = eq or self.current_eq or self._apo_state.get("eq")
        if eq is None:
            return False
        if not eq.get("quality_ok", True):
            QMessageBox.warning(self, "无法应用", "测量电平或校正范围异常，请重新测量后再应用。")
            return False
        if self.apply_worker is not None and self.apply_worker.isRunning():
            return False
        live_spatial = expected_eq is not None
        if not live_spatial:
            self._stop_play()
        worker = ApplyWorker(
            eq["text"],
            eq["preamp"],
            enabled=enabled,
            reload=False,
            parent=self,
            expected_eq=expected_eq,
        )
        self.apply_worker = worker
        self._eq_busy = True
        self._refresh_apo_ui()
        self.btn_apply.setEnabled(False)
        self.btn_toggle.setEnabled(False)
        if not auto:
            self.statusBar().showMessage("正在更新 EQ 配置…")
        worker.done.connect(lambda res: self._on_apply_done(res, auto, restore_on_failure, live_spatial=live_spatial))
        worker.start()
        return True

    def _on_apply_done(self, result: dict, auto: bool, restore_on_failure=False, *, live_spatial=False):
        self._eq_busy = False
        if restore_on_failure and result.get("ok"):
            self._restore_eq = None
        if not live_spatial:
            apo.invalidate_cache()
        self._update_apo_status()
        if result.get("ok") and self.verify_curve:
            saved = self._apo_state.get("eq")
            verified = self.verify_curve
            if not saved or (saved["text"], saved["preamp"]) != (
                verified.get("applied_eq_text"), verified.get("applied_preamp_db")
            ):
                self._clear_verification()
                self._refresh_apo_ui()
        if live_spatial:
            if not result.get("ok"):
                self.statusBar().showMessage(str(result.get("message", "实时声像更新失败。")), 6000)
            return
        if result.get("ok"):
            message = result.get("message", "已应用")
            self.statusBar().showMessage(message, 6000)
            if result.get("path"):
                self.lbl_meas_status.setText("EQ 配置已开启，可在右上角关闭并对比效果。" if result.get("enabled") else "EQ 配置已关闭，可在右上角重新开启。")
            return
        message = str(result.get("message", "应用失败"))
        if result.get("need_setup"):
            message += "\n\n请先完成「授权系统接入」。"
        elif result.get("need_install"):
            message += "\n\n请打开「获取 Equalizer APO」。"
        if restore_on_failure:
            self._restore_previous_eq()
        QMessageBox.warning(self, "未应用", message)

    def _apply_eq(self):
        if self._eq_busy or self._measuring or self._restore_eq is not None:
            return
        if self._update_timer.isActive():
            self._update_timer.stop()
            self._recompute()
        self._update_apo_status()
        reason = self._system_apply_issue()
        if reason:
            QMessageBox.warning(self, "无法应用到系统", reason)
            return
        if self._apo_state.get("attached", 0) > 1 and QMessageBox.question(
            self, "多个输出已挂载",
            "系统配置可能同时影响多个已挂载的输出。继续应用当前曲线？",
            QMessageBox.Ok | QMessageBox.Cancel, QMessageBox.Cancel,
        ) != QMessageBox.Ok:
            return
        self._run_apply(enabled=True)

    def _toggle_eq(self):
        if self.current_eq is None and not self._apo_state.get("eq"):
            QMessageBox.information(self, "提示", "请先完成测量或加载演示数据。")
            return
        enabled = bool(self._apo_state.get("enabled"))
        target = not enabled
        self.statusBar().showMessage("正在关闭 EQ…" if enabled else "正在开启 EQ…")
        self._run_apply(enabled=target, auto=True, eq=self._apo_state.get("eq"))
        if enabled:
            self.lbl_meas_status.setText("正在关闭 EQ，稍候即可对比“没校正”的声音。")
        else:
            self.lbl_meas_status.setText("正在开启 EQ。")

    def _bypass_audition_system_eq(self):
        self._update_apo_status()
        if self._apo_state.get("enabled") and self.btn_audition_bypass_system.isEnabled():
            self._run_apply(enabled=False, auto=True, eq=self._apo_state["eq"])

    def _export_eq(self):
        if self._update_timer.isActive():
            self._recompute_pending()
        if not self._can_export():
            return
        default_dir = os.path.join(os.path.expanduser("~"), "Documents", "RoomEQ")
        stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M")
        path, _ = QFileDialog.getSaveFileName(
            self, "导出 EQ 配置", os.path.join(default_dir, f"{APP_NAME}_config_{stamp}.txt"), "配置文件 (*.txt)"
        )
        if not path:
            return
        try:
            apo.export_correction(self.current_eq["text"], self.current_eq["preamp"], path)
        except Exception as exc:  # noqa: BLE001
            QMessageBox.warning(self, "导出失败", str(exc))
            return
        self.statusBar().showMessage(f"已导出：{path}", 5000)
        QMessageBox.information(self, "导出成功", f"配置已保存到：\n{path}")

    # ---------------------------------------------------------------- 生命周期

    def show_updates(self):
        self.update_dialog.show()
        self.update_dialog.raise_()
        self.update_dialog.activateWindow()

    def _show_update_indicator(self, available):
        self.btn_updates.setText("有新版本" if available else "软件更新")
        if available:
            self.statusBar().showMessage("有新的 AutoEQ 正式版本，可在「软件更新」中查看。", 7000)

    def _request_update_install(self):
        if self._measuring or self._eq_busy or self._restore_eq is not None:
            self.update_panel.status.setText("请先完成当前测量或系统 EQ 操作，再关闭并更新。")
            return
        self.update_panel.install_pending = True
        if not self.close():
            self.update_panel.install_pending = False

    def _close_after_update_cancel(self):
        if self._close_waiting_for_update:
            self._close_waiting_for_update = False
            self.close()

    def closeEvent(self, event):
        if self.update_panel.worker is not None:
            self._close_waiting_for_update = True
            self.update_panel.cancel()
            self.statusBar().showMessage("正在取消更新操作，请稍后关闭窗口。")
            event.ignore()
            return
        if self._measure_pending or self._restore_eq is not None:
            self._cancel_measure()
            self.statusBar().showMessage("正在结束测量并恢复 EQ，请稍后关闭窗口。")
            event.ignore()
            return
        self._system_spatial_timer.stop()
        self._stop_rta()
        if self.measure_worker is not None and self.measure_worker.isRunning():
            self.measure_worker.cancel()
            self.measure_worker.wait(2000)
        self._stop_play_worker()
        for worker in (self.prepare_worker, self.apply_worker, self.setup_worker):
            if worker is not None and worker.isRunning():
                worker.wait(3000)
        workers = (self.measure_worker, self.play_worker, self.prepare_worker, self.apply_worker, self.setup_worker)
        if any(worker is not None and worker.isRunning() for worker in workers):
            self.statusBar().showMessage("后台任务尚未结束，请稍后关闭窗口。")
            event.ignore()
            return
        if self.update_panel.install_pending:
            if not self.update_panel.handoff():
                event.ignore()
                return
        else:
            self.update_panel.discard()
        self.update_dialog.hide()
        self.config_dialog.hide()
        self.mobile.disconnect()
        event.accept()

    def selftest(self) -> bool:
        """无界面自检：验证演示、智能调音、坐标范围和时域图表。"""
        self._run_demo()
        tuned = self._auto_tune()
        self.plot_resp.set_axis_ranges(40, 800, -20, 10)
        self._show_analysis(self.time_domain)
        QApplication.processEvents()
        frequency_limits = self.plot_corr.viewRange()[0]
        decay = self.time_domain.decay_image.image
        return bool(tuned and self.current_eq and self.current_eq["text"].startswith("GraphicEQ:")
                    and decay is not None and np.isfinite(decay).any()
                    and np.allclose(frequency_limits, np.log10([40, 800])))
