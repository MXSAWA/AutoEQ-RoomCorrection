"""Pairing UI and main-thread adapter for the phone measurement assistant."""

from __future__ import annotations

import io
import secrets
import sys
import threading
import time

import numpy as np
from PySide6.QtCore import QObject, QSignalBlocker, Qt, QTimer, Signal
from PySide6.QtGui import QPixmap
from PySide6.QtWidgets import (
    QApplication, QComboBox, QDialog, QHBoxLayout, QLabel, QMessageBox,
    QPushButton, QVBoxLayout, QInputDialog, QSizePolicy,
)

from .mobile_server import MobileServer
from .mobile_firewall import TemporaryAccess
from .mobile_network import interfaces, firewall_hint, network_hint
from .mobile_tls import create_context


def qr_pixmap(url):
    import segno

    image = io.BytesIO()
    code = segno.make_qr(url, error="m")
    # Use whole modules, including the quiet zone, inside the 244 px QR label.
    size, _ = code.symbol_size(scale=1, border=4)
    code.save(image, kind="png", scale=max(1, 244 // size), border=4)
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
    """Pairing and network diagnostics. A new QR must not tear down a live listener."""

    def __init__(self, controller):
        super().__init__(controller.window)
        self.controller = controller
        self.host = None
        self.probe = {}
        self.setWindowTitle("AutoEQ · 手机麦克风")
        self.setFixedWidth(680)
        layout = QVBoxLayout(self)
        layout.setContentsMargins(22, 20, 22, 18)
        layout.setSpacing(14)
        heading = _label("手机麦克风")
        heading.setStyleSheet("font-size: 22px; font-weight: 700;")
        layout.addWidget(heading)
        layout.addWidget(_label("手机和电脑连接同一局域网。iPhone 请用系统相机扫码，在 Safari 中打开。"))
        columns = QHBoxLayout()
        columns.setSpacing(20)
        layout.addLayout(columns)
        left, right = QVBoxLayout(), QVBoxLayout()
        columns.addLayout(left)
        columns.addLayout(right, 1)
        self.code = QLabel()
        self.code.setFixedSize(244, 244)
        self.code.setAlignment(Qt.AlignCenter)
        self.code.setStyleSheet("font: bold 29px 'Consolas';")
        self.address = _label()
        self.address.setAlignment(Qt.AlignCenter)
        self.address.setTextInteractionFlags(Qt.TextSelectableByMouse)
        left.addWidget(self.code)
        left.addWidget(self.address)
        left.addStretch()
        self.adapters = QComboBox()
        self.adapters.setAccessibleName("电脑局域网地址")
        self.adapters.setMinimumWidth(0)
        self.adapters.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Fixed)
        right.addWidget(self.adapters)
        self.status = _label()
        self.status.setObjectName("workActivity")
        right.addWidget(self.status)
        self.hint = _label()
        right.addWidget(self.hint)
        self.network = _label()
        self.network.setObjectName("hint")
        right.addWidget(self.network)
        self.firewall = _label()
        self.firewall.setObjectName("hint")
        right.addWidget(self.firewall)
        self.access_button = QPushButton("扫码超时？临时放行手机")
        self.access_button.clicked.connect(self.request_access)
        right.addWidget(self.access_button)
        right.addStretch()
        self.certificate = _label()
        self.certificate.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.certificate.setObjectName("hint")
        layout.addWidget(self.certificate)
        buttons = QHBoxLayout()
        layout.addLayout(buttons)
        retry = QPushButton("重新配对")
        retry.setToolTip("同一网卡下更新二维码，原二维码立即失效。")
        retry.clicked.connect(self.restart)
        buttons.addWidget(retry)
        buttons.addStretch()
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
        choices = interfaces()
        old = self.adapters.currentData()
        with QSignalBlocker(self.adapters):
            self.adapters.clear()
            for host, name in choices.items():
                self.adapters.addItem(f"{name}  ·  {host}", host)
            if old in choices:
                self.adapters.setCurrentIndex(self.adapters.findData(old))
        host = self.adapters.currentData()
        self.allow.setEnabled(False)
        self.code.clear()
        self.certificate.clear()
        self.address.clear()
        self.network.clear()
        self.firewall.clear()
        self.access_button.hide()
        self.waiting_for_scan = True
        self.started = time.monotonic()
        self.hint.setText("请确认正在使用的 Wi-Fi 或以太网连接正常。")
        if not host:
            c.close_server()
            self.status.setText("未找到局域网 IPv4 地址。接入网络后点「重新配对」。")
            return
        try:
            if host == self.host and c.server:
                url = c.server.renew()
            else:
                c.close_server()
                self.host = host
                context, self.fingerprint = create_context(host)
                server = MobileServer(host, context, lambda action: c.command.emit(server, action))
                c.server = server
                url = server.start()
                self.probe = {}
                threading.Thread(target=_probe, args=(self.probe, host), daemon=True).start()
            self.address.setText(url.split("/#")[0])
            # The native scanner authenticates this exact TLS leaf before it
            # transmits the one-time code. Neither value enters the HTTP URL.
            self.code.setPixmap(qr_pixmap(url + "." + self.fingerprint.replace(":", "")))
            self.certificate.setText("请勿分享二维码。遇到证书提示时请核对地址和 SHA-256 指纹，无法核实请取消。\n"
                                     + self.fingerprint[:47] + "\n" + self.fingerprint[48:])
            self.network.setText(network_hint(host))
            self.update_state()
        except (ImportError, RuntimeError, ValueError, OSError) as exc:
            c.close_server()
            self.status.setText(f"服务未启动。请核对网卡和运行依赖。\n{exc}")

    def request_access(self):
        c = self.controller
        server = c.server
        if not server or server.expired or server.paired:
            return
        if c.access and c.access.state in ("active", "pending", "closing"):
            c.access.revoke()
            return
        value, ok = QInputDialog.getText(
            self, "仅放行这台手机", "请输入手机 Wi-Fi 详情中的 IPv4 地址。\n"
            + network_hint(self.host) + "\n仅在可信网络使用。取消配对或断开后移除，最长 30 分钟。")
        if not ok or c.server is not server or server.expired or server.paired:
            return
        try:
            access = TemporaryAccess(self.host, value, server.port)
        except ValueError as exc:
            QMessageBox.warning(self, "请检查手机地址", str(exc))
            return
        reply = QMessageBox.question(
            self, "允许本次连接？",
            f"仅允许 {access.phone} 连接此程序的 {self.host} TCP {server.port} 端口。\n"
            "Windows 将请求管理员权限。断开或取消时自动清理，最长 30 分钟，不会关闭防火墙。",
            QMessageBox.Ok | QMessageBox.Cancel, QMessageBox.Cancel)
        if reply == QMessageBox.Ok and c.server is server and not server.expired and not server.paired:
            c.access = access
            access.start()
            self.update_state()

    def update_state(self):
        c = self.controller
        server = c.server
        if not server:
            return
        if server.expired or time.monotonic() - self.started >= 300:
            self.status.setText(server.reason or "配对已过期或手机已断开，请点「重新配对」。")
            self.allow.setEnabled(False)
            self.code.clear()
            self.address.clear()
            self.certificate.clear()
            self.access_button.hide()
            self.firewall.clear()
            self.hint.setText("本次连接已结束。请在新二维码出现后再扫码。")
            c.close_server()
            return
        info = server.info
        if not server.paired:
            stage = server.stage
            remaining = server.remaining
            self.status.setText(f"{_STAGES.get(stage, '等待扫码')}    {remaining // 60}:{remaining % 60:02d}")
            tip = _TIPS.get(stage, "请用系统相机扫码。")
            if stage == "waiting" and time.monotonic() - self.started > 8:
                tip = "尚未收到连接。若手机一直加载，请检查网卡、访客隔离和防火墙。"
            self.hint.setText(tip)
            self._update_firewall()
        else:
            if self.waiting_for_scan:
                self.waiting_for_scan = False
                self.code.setText(server.pair_number)
                self.address.setText("核对两端的六位配对码")
                self.certificate.clear()
                self.firewall.clear()
                self.network.clear()
                self.access_button.hide()
            if not info:
                remaining = server.remaining
                status, hint = _PERMISSION_TIPS.get(server.permission, _PERMISSION_TIPS[""])
                self.status.setText(f"{status}    {remaining // 60}:{remaining % 60:02d}")
                self.hint.setText(hint)
        if info and not self.allow.isEnabled():
            self.status.setText(f"配对码  {server.pair_number}  ·  {info['rate']} Hz\n{info['device']}\n{info['processing']}")
            self.hint.setText("配对码一致后再允许。手机可控制电脑播放测试音和试听音频，请先降低音量。修改系统 EQ 仍需电脑确认。")
            self.allow.setEnabled(True)
        server.update({"status": "请在电脑上点「允许测量与遥控」。", "actions": [],
                       "output": c.output(), "progress": 0, "curve": None})

    def _update_firewall(self):
        access = self.controller.access
        state = access.state if access else None
        message = self.probe.get("hint", "正在读取网络和防火墙状态…")
        button = "扫码超时？临时放行手机"
        if state == "pending":
            message, button = "请确认 Windows 管理员提示。", "取消放行"
        elif state == "active":
            message, button = f"已临时放行 {access.phone}，请重扫当前码。", "撤销临时放行"
        elif state == "closing":
            message = "正在移除临时规则…"
        elif state == "closed":
            message = "本次临时放行已结束。"
        elif state == "denied":
            message = "未获得管理员权限，未放行。"
        elif state in ("error", "unknown"):
            message = "无法确认放行状态。请在高级防火墙中检查 AutoEQ Mobile 规则。"
        self.firewall.setText(message)
        self.access_button.setText(button)
        self.access_button.setEnabled(state not in ("closing", "unknown"))
        self.access_button.setVisible(sys.platform == "win32")


_STAGES = {"waiting": "等待扫码", "tcp": "收到连接 · 等待 HTTPS", "tls": "HTTPS 已连接", "page": "已请求配对页"}
_PERMISSION_TIPS = {
    "": ("等待启用麦克风", "请在手机页面启用麦克风，保持页面在前台。"),
    "starting": ("正在启用麦克风", "请允许浏览器使用麦克风，等待手机收到音频。"),
    "denied": ("手机未授权麦克风", "请在浏览器的网站设置中允许麦克风，回到手机页面重试。"),
    "noaudio": ("未收到麦克风采样", "请断开蓝牙耳机，结束通话或其他录音，再在手机页面重试。"),
    "unavailable": ("麦克风不可用", "请检查录音设备和浏览器。iPhone 请使用 Safari，若已离开页面可重新配对。"),
}
_TIPS = {
    "waiting": "扫码后，请用系统浏览器打开链接。",
    "tcp": "若浏览器提示证书问题，请先核对下方指纹。无法验证时停止连接。",
    "tls": "等待浏览器请求配对页。请检查系统浏览器是否拦截加载。",
    "page": "等待配对请求。请用系统浏览器扫描最新的完整二维码，勿手动输入下方地址。",
}


def _probe(result, host):
    result["hint"] = firewall_hint(host)


class MobileController(QObject):
    command = Signal(object, str)

    def __init__(self, window, points):
        super().__init__(window)
        self.window = window
        self.points = points
        self.access = None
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
        if self.access and self.access.state in ("closed", "closing", "denied", "error"):
            self.access = None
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
        if self.access:
            self.access.revoke()
            self.watch_cleanup(self.access)
            self.access = None
        if self.server:
            self.server.close()
            self.server = None

    def watch_cleanup(self, access, attempts=25):
        if access.state in ("closed", "denied"):
            return
        if attempts and access.state not in ("unknown", "error"):
            QTimer.singleShot(500, self, lambda: self.watch_cleanup(access, attempts - 1))
            return
        self.window.statusBar().showMessage(
            "无法确认临时放行已撤销，请在 Windows 高级防火墙中核对 AutoEQ Mobile 规则。", 15000)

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

    def point_count(self):
        w = self.window
        if not self.spec or not w.measure_points or w.measurement.get("setup") != w._measurement_setup():
            return 0
        return min(3, len(w.measure_points))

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
        completed = self.point_count()
        if completed:
            if completed < 3:
                choices["left" if completed == 1 else "right"] = w.btn_work_add
            choices.update(tune=w.btn_auto_tune, apply=w.btn_apply)
        else:
            choices.pop("b")
        return [name for name, button in choices.items() if button.isEnabled()]

    def curve(self):
        w = self.window
        p = w.plan_overview
        if p.response is None or not self.point_count():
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
            reason = getattr(self.server, "reason", "")
            self.disconnect()
            if reason:
                self.window.lbl_meas_status.setText(reason)
                self.window.statusBar().showMessage(reason, 7500)
            return
        w = self.window
        if self.access and self.access.state in ("closed", "unknown"):
            self.disconnect()
            w.statusBar().showMessage("临时放行已到期或无法确认，已断开，请重新配对。", 8000)
            return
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
            "points": self.point_count(), "measuring": w._measuring,
            "verifying": bool(w._measuring and (active.get("verify") or active.get("repeat_primary"))),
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
