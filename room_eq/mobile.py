"""Pairing UI and main-thread adapter for the phone measurement assistant."""

from __future__ import annotations

import io
import secrets

import numpy as np
from PySide6.QtCore import QObject, Qt, QTimer, Signal
from PySide6.QtGui import QPixmap
from PySide6.QtWidgets import (
    QApplication, QComboBox, QDialog, QHBoxLayout, QLabel, QMessageBox,
    QPushButton, QVBoxLayout,
)

from .mobile_server import MobileServer, is_local
from .mobile_tls import create_context


def interfaces():
    from PySide6.QtNetwork import QNetworkInterface

    adapters = {}
    priority = {QNetworkInterface.Wifi: 0, QNetworkInterface.Ethernet: 1}
    for nic in sorted(QNetworkInterface.allInterfaces(), key=lambda item: priority.get(item.type(), 2)):
        if not nic.flags() & QNetworkInterface.IsRunning or nic.flags() & QNetworkInterface.IsLoopBack:
            continue
        for entry in nic.addressEntries():
            host = entry.ip().toString()
            if entry.ip().toIPv4Address() and is_local(host) and not host.startswith("127."):
                adapters[host] = nic.humanReadableName()
    return adapters


def qr_pixmap(url):
    import segno

    image = io.BytesIO()
    segno.make_qr(url, error="m").save(image, kind="png", scale=5, border=4)
    pixmap = QPixmap()
    if not pixmap.loadFromData(image.getvalue(), "PNG"):
        raise RuntimeError("无法生成手机配对二维码。")
    return pixmap


def _label(text=""):
    label = QLabel(text)
    label.setTextFormat(Qt.PlainText)
    label.setWordWrap(True)
    return label


class PairDialog(QDialog):
    """The PC must accept the microphone before actions or playback are allowed."""

    def __init__(self, controller):
        super().__init__(controller.window)
        self.controller = controller
        self.setWindowTitle("AutoEQ · 手机麦克风")
        self.setFixedWidth(452)
        layout = QVBoxLayout(self)
        layout.setContentsMargins(22, 18, 22, 18)
        layout.setSpacing(10)
        heading = _label("手机麦克风")
        heading.setStyleSheet("font-size: 22px; font-weight: 700;")
        layout.addWidget(heading)
        layout.addWidget(_label("手机和电脑连入同一网络，扫码后用浏览器启用麦克风。"))
        self.adapters = QComboBox()
        for host, name in interfaces().items():
            self.adapters.addItem(f"{host}  ·  {name}", host)
        layout.addWidget(self.adapters)
        self.code = QLabel()
        self.code.setAlignment(Qt.AlignCenter)
        layout.addWidget(self.code)
        self.status = _label()
        self.status.setObjectName("workActivity")
        layout.addWidget(self.status)
        self.certificate = _label()
        self.certificate.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.certificate.setStyleSheet('font: 11px "Consolas";')
        layout.addWidget(self.certificate)
        self.hint = _label()
        self.hint.setObjectName("hint")
        layout.addWidget(self.hint)
        buttons = QHBoxLayout()
        layout.addLayout(buttons)
        retry = QPushButton("重新配对")
        retry.clicked.connect(self.restart)
        buttons.addWidget(retry)
        cancel = QPushButton("取消")
        cancel.clicked.connect(self.reject)
        buttons.addWidget(cancel)
        self.allow = QPushButton("允许测量与遥控")
        self.allow.setObjectName("primary")
        self.allow.clicked.connect(self.accept)
        buttons.addWidget(self.allow)
        self.adapters.currentIndexChanged.connect(self.restart)
        self.restart()

    def restart(self):
        c = self.controller
        c.close_server()
        self.code.clear()
        self.waiting_for_scan = True
        self.certificate.clear()
        self.allow.setEnabled(False)
        self.hint.setText("二维码仅限一台手机使用，5 分钟有效。请勿分享。")
        host = self.adapters.currentData()
        if not host:
            self.status.setText("未找到局域网 IPv4 地址。请接入家庭 Wi-Fi 或有线网络后重新打开。")
            return
        try:
            context, fingerprint = create_context(host)
            server = MobileServer(host, context, lambda action: c.command.emit(server, action))
            c.server = server
            url = server.start()
            self.code.setPixmap(qr_pixmap(url))
            self.certificate.setText("SHA-256\n" + fingerprint[:47] + "\n" + fingerprint[48:])
            self.status.setText(url.split("/#")[0] + "  ·  5 分钟内扫码")
            self.hint.setText("仅在可信网络使用。默认使用临时证书，如遇浏览器警告，请先逐项核对地址和证书指纹。无法核实请取消。")
            self.update_state()
        except (ImportError, RuntimeError, ValueError, OSError) as exc:
            c.close_server()
            self.status.setText(f"连接服务未启动。请检查网络和运行依赖。\n{exc}")

    def update_state(self):
        c = self.controller
        server = c.server
        if not server:
            return
        if server.expired:
            c.close_server()
            self.allow.setEnabled(False)
            self.code.clear()
            self.status.setText("二维码已过期或手机已断开，请重新配对。")
            return
        info = server.info
        if server.paired and self.waiting_for_scan:
            self.waiting_for_scan = False
            self.code.clear()
            self.certificate.clear()
            self.status.setText(f"配对码  {server.pair_number}  ·  等待手机启用麦克风…")
            self.hint.setText("请核对手机显示的六位配对码，保持手机页面在前台。")
        if info and not self.allow.isEnabled():
            self.status.setText(f"配对码  {server.pair_number}  ·  {info['rate']} Hz\n{info['device']}\n{info['processing']}")
            self.hint.setText("请核对手机上的六位配对码。允许后手机可控制电脑播放测试音和试听音频。修改系统 EQ 仍需电脑确认。请先降低音量。")
            self.allow.setEnabled(True)
        server.update({"status": "请在电脑上点「允许测量与遥控」。", "actions": [],
                       "output": c.output(), "progress": 0, "curve": None})


class MobileController(QObject):
    command = Signal(object, str)

    def __init__(self, window, points):
        super().__init__(window)
        self.window = window
        self.points = points
        self.server = None
        self.spec = None
        self.dialog = None
        self.remote_play = False
        self.clock = QTimer(self)
        self.clock.setInterval(250)
        self.clock.timeout.connect(self.tick)
        self.command.connect(self.dispatch, Qt.QueuedConnection)

    def output(self):
        return (self.window._sel_out_spec() or {}).get("name", "未选择音箱")

    def toggle(self):
        w = self.window
        if self.server:
            self.disconnect()
            return
        if w._measuring or w._eq_busy or w._restore_eq is not None:
            return
        if w.mic_calibration is not None:
            QMessageBox.information(w, "请先移除原麦克风校准", "请先保存工程，在「设置 → 测量设置」清除原麦克风的校准文件，以免误用于手机。")
            return
        self.dialog = PairDialog(self)
        self.clock.start()
        accepted = self.dialog.exec() == QDialog.Accepted
        self.dialog.deleteLater()
        self.dialog = None
        if not accepted or not self.server or not self.server.info:
            self.close_server()
            self.clock.stop()
            return
        self.activate()

    def activate(self):
        w = self.window
        info = self.server.info
        if not info:
            self.disconnect()
            return
        w._stop_rta()
        # Non-secret per-capture-session id. Never persist a token, address or device label.
        self.spec = (f"手机麦克风 · {info['rate']} Hz", "AutoEQ Mobile", secrets.randbits(48))
        w.lbl_mobile.setText(f"手机 · {info['rate'] / 1000:g} kHz")
        w.lbl_mobile.setToolTip("手机麦克风未经单独标定。实时频谱仅支持本地输入。")
        w.lbl_meas_status.setText("手机已连接。请保持页面亮屏并将手机放在主听位。")
        self.sync_controls()
        w._refresh_apo_ui()
        self.clock.start()
        self.tick()

    def sync_controls(self):
        w = self.window
        active = self.spec is not None
        w.cb_in.setVisible(not active)
        w.lbl_mobile.setVisible(active)
        w.btn_mobile.setText("断开手机" if active else "连接手机")
        w.btn_mobile.setEnabled(active or not (w._measuring or w._eq_busy or w._restore_eq is not None))
        w.btn_rta.setEnabled(not active and not w._measuring)
        w.btn_rta.setToolTip("实时频谱仅支持电脑本地麦克风。" if active else "")
        w.btn_mic_cal.setEnabled(not active and not w._measuring)
        w.chk_auto_apply.setEnabled(not active)
        w.chk_auto_apply.setToolTip("手机测量期间暂停自动写入，请在电脑确认应用。" if active else
                                   "第三个有效测点完成后生成智能方案。所选输出是唯一已挂载设备且可写入时自动应用。")

    def close_server(self):
        if self.server:
            self.server.close()
            self.server = None

    def disconnect(self):
        self.clock.stop()
        w = self.window
        if (w._active_measurement or {}).get("mobile") is not None:
            w._cancel_measure()
        if self.remote_play:
            w._stop_play()
            self.remote_play = False
        self.close_server()
        if self.spec:
            self.spec = None
            self.sync_controls()
            w._refresh_apo_ui()
            w.lbl_meas_status.setText("手机已断开。下次连接请重新测量主听位。")
            w.statusBar().showMessage("手机已断开，已恢复电脑麦克风选择。", 6000)

    def actions(self):
        w = self.window
        if not self.spec or not self.server or not self.server.info:
            return []
        if w._measuring:
            return ["cancel"] if w.btn_work_cancel.isEnabled() else []
        if QApplication.activeModalWidget() or w._eq_busy or w._restore_eq is not None or w._blind_comparison:
            return []
        choices = {"level": w.btn_check_level, "main": w.btn_work_measure, "verify": w.btn_work_verify,
                   "a": w.btn_play_a, "b": w.btn_play_b, "stop": w.btn_stop}
        if w.measure_points and w.measurement.get("setup") == w._measurement_setup():
            if len(w.measure_points) in (1, 2):
                choices["left" if len(w.measure_points) == 1 else "right"] = w.btn_work_add
            choices.update(tune=w.btn_auto_tune, apply=w.btn_apply)
        else:
            choices.pop("b")
        return [name for name, button in choices.items() if button.isEnabled()]

    def curve(self):
        w = self.window
        p = w.plan_overview
        if (p.response is None or not w.measure_points
                or w.measurement.get("setup") != w._measurement_setup()):
            return None

        bins = np.linspace(0, len(p.frequencies) - 1, 200, dtype=int)

        def series(values):
            return [] if values is None else np.round(np.asarray(values)[bins], 2).tolist()

        return dict(hz=series(p.frequencies), raw=series(p.response), target=series(p.target),
                    eq=series(p.prediction), verified=series(p.verification))

    def tick(self):
        if self.dialog:
            self.dialog.update_state()
            return
        if not self.server or self.server.expired:
            self.disconnect()
            return
        w = self.window
        active = w._active_measurement or {}
        index = active.get("point_index")
        status = w.lbl_meas_status.text()
        if QApplication.activeModalWidget():
            status = "请查看电脑上的确认窗口。" + status
        elif not w._sel_out_spec():
            status = "请先在电脑底部选择播放测试音的音箱。"
        elif not w._measuring and w._apo_state.get("enabled"):
            status += " 系统 EQ 已开启，A/B 试听前请在电脑上旁路。"
        if not w._blind_comparison and (w.btn_play_a.isChecked() or w.btn_play_b.isChecked()):
            status = "正在试听 A · 原声" if w.btn_play_a.isChecked() else "正在试听 B · 完整方案"
        self.server.update({
            "output": self.output(), "status": status, "approved": True,
            "level": w.lbl_level_check_status.text(),
            "progress": w.work_progress.value() if w._measuring else 0,
            "point": self.points[index][0] if index is not None else "",
            "channel": next((s for s in ("左声道", "右声道", "单路输出") if s in status), ""),
            "actions": self.actions(), "curve": self.curve(),
        })

    def dispatch(self, server, action):
        w = self.window
        if self.server is not server or action not in self.actions():
            return
        if action in ("main", "left", "right"):
            w._start_measure(extra_point=action != "main", remote=True)
        elif action == "level":
            w._start_level_check()
        elif action == "verify":
            w._start_verify_measure(remote=True)
        elif action == "cancel":
            w._cancel_measure()
        elif action == "tune":
            if w._auto_tune():
                w._open_workbench_stage("plan")
                w.lbl_meas_status.setText("已按当前测点生成方案，请试听后再应用。")
        elif action in ("a", "b"):
            self.remote_play = True
            w._play(action == "b")
        elif action == "stop":
            w._stop_play()
            self.remote_play = False
        elif action == "apply":
            eq, output = w.current_eq, w._sel_out_spec()
            accepted = QMessageBox.question(w, "手机请求应用系统 EQ", f"将当前方案应用到 {self.output()}？",
                                             QMessageBox.Ok | QMessageBox.Cancel, QMessageBox.Cancel)
            if (accepted == QMessageBox.Ok and self.server is server and eq is w.current_eq
                    and output == w._sel_out_spec() and "apply" in self.actions()):
                w._apply_eq()
        self.tick()
