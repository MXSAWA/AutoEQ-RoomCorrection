"""Qt controls for checking, downloading and applying an AutoEQ update."""

from pathlib import Path
import shutil
import time

from PySide6.QtCore import QThread, QUrl, Signal
from PySide6.QtGui import QDesktopServices
from PySide6.QtWidgets import (
    QHBoxLayout, QLabel, QPlainTextEdit, QProgressBar, QPushButton, QVBoxLayout, QWidget,
)

from . import __version__, updates
from .widgets import ToggleSwitch


class UpdateWorker(QThread):
    progress = Signal(int, int)

    def __init__(self, action, parent):
        super().__init__(parent)
        self.action = action
        self.result = None
        self.error = None

    def run(self):
        try:
            self.result = self.action(self.isInterruptionRequested, self.progress.emit)
        except Exception as exc:  # Surface transport, file and archive failures in the update page.
            self.error = str(exc) or type(exc).__name__


class UpdatePanel(QWidget):
    release_found = Signal(bool)
    install_requested = Signal()
    worker_idle = Signal()

    def __init__(self, settings):
        super().__init__()
        self.settings = settings
        self.root, self.kind = updates.install_location()
        self.release = None
        self.stage = None
        self.worker = None
        self.install_pending = False
        self.cancel_requested = False

        layout = QVBoxLayout(self)
        layout.setContentsMargins(14, 12, 14, 12)
        layout.setSpacing(9)
        distribution = {"portable": "Windows 便携版", "setup": "Windows 安装版"}.get(self.kind, "手动更新")
        title = QLabel(f"AutoEQ v{__version__} · {distribution}")
        title.setObjectName("dialogTitle")
        layout.addWidget(title)

        self.auto_check = ToggleSwitch("启动时自动检查更新")
        self.auto_check.setChecked(str(settings.value("updates/auto_check", True)).lower() in ("true", "1"))
        self.auto_check.toggled.connect(lambda enabled: self.settings.setValue("updates/auto_check", enabled))
        layout.addWidget(self.auto_check)

        self.status = QLabel()
        self.status.setWordWrap(True)
        self.status.setText("检查 GitHub 上的正式版本。" if self.kind else "此运行版本可检查新版。安装请使用 GitHub 发布包。")
        layout.addWidget(self.status)

        row = QHBoxLayout()
        self.check_button = QPushButton("检查更新")
        self.check_button.clicked.connect(self.check)
        row.addWidget(self.check_button)
        self.download_button = QPushButton("下载更新")
        self.download_button.setObjectName("primary")
        self.download_button.clicked.connect(self.download)
        row.addWidget(self.download_button)
        self.install_button = QPushButton("关闭并更新")
        self.install_button.setObjectName("primary")
        self.install_button.clicked.connect(self.confirm_install)
        row.addWidget(self.install_button)
        self.cancel_button = QPushButton("取消")
        self.cancel_button.clicked.connect(self.cancel)
        row.addWidget(self.cancel_button)
        row.addStretch(1)
        layout.addLayout(row)
        self.bar = QProgressBar()
        self.bar.hide()
        layout.addWidget(self.bar)

        links = QHBoxLayout()
        releases = QPushButton("打开 GitHub 发布页")
        releases.clicked.connect(lambda: QDesktopServices.openUrl(QUrl(updates.RELEASES_URL)))
        links.addWidget(releases)
        self.log_button = QPushButton("查看更新日志")
        self.log_button.hide()
        links.addWidget(self.log_button)
        links.addStretch(1)
        layout.addLayout(links)

        self.notes = QPlainTextEdit()
        self.notes.setReadOnly(True)
        self.notes.setMinimumHeight(140)
        self.notes.setPlaceholderText("发布说明")
        self.notes.hide()
        layout.addWidget(self.notes, 1)
        layout.addStretch(1)
        self._update_controls()

    def _update_controls(self):
        busy = self.worker is not None
        self.check_button.setEnabled(not busy and self.stage is None)
        self.download_button.setVisible(bool(not busy and self.release and self.release.asset and self.stage is None))
        self.install_button.setVisible(self.stage is not None)
        self.cancel_button.setVisible(busy or self.stage is not None)
        self.cancel_button.setEnabled(True)
        self.bar.setVisible(busy and self.bar.property("downloading") is True)

    def startup_check(self):
        try:
            last_check = float(self.settings.value("updates/last_check", 0))
        except (ValueError, TypeError):
            last_check = 0
        if self.kind and self.auto_check.isChecked() and 0 <= time.time() - last_check < 86400:
            return
        if self.kind and self.auto_check.isChecked():
            self.check()

    def _start(self, action, callback, downloading=False):
        worker = UpdateWorker(action, self)
        self.worker = worker
        self.cancel_requested = False
        self.bar.setProperty("downloading", downloading)
        self.bar.setRange(0, 0)
        worker.progress.connect(self._update_progress)
        worker.finished.connect(lambda: self._complete(worker, callback))
        self._update_controls()
        worker.start()

    def check(self):
        if self.worker is not None or self.stage is not None:
            return
        self.status.setText("正在检查 GitHub 上的正式版本…")
        self._start(lambda *_: updates.check_latest(self.kind), self._checked)

    def _checked(self, release):
        self.settings.setValue("updates/last_check", time.time())
        self.release = release
        self.release_found.emit(release is not None)
        self.notes.setPlainText(release.notes if release else "")
        self.notes.setVisible(bool(release and release.notes))
        if release is None:
            self.status.setText(f"暂无比 v{__version__} 更新的正式版。")
        elif release.asset:
            size = f" · {release.asset.size / 1024**2:.1f} MB" if release.asset.size else ""
            self.status.setText(f"发现 v{release.version}{size}。可先下载，准备好后关闭应用更新。")
        else:
            self.status.setText(f"发现 v{release.version}。请在 GitHub 发布页查看适用的包。")

    def download(self):
        if self.worker is not None or self.stage is not None or not self.release or not self.release.asset:
            return
        self.status.setText(f"正在下载 v{self.release.version}…")
        self._start(
            lambda cancelled, progress: updates.stage_update(self.release, self.root, self.kind, cancelled, progress),
            self._downloaded, downloading=True,
        )

    def _update_progress(self, done, total):
        if self.cancel_requested:
            return
        if total > 0:
            self.bar.setRange(0, 100)
            self.bar.setValue(done * 100 // total)
        elif total == 0:
            self.bar.setRange(0, 0)
            self.status.setText("下载已完成，正在核对和准备更新包…")
        else:
            self.status.setText(f"已下载 {done / 1024**2:.1f} MB…")

    def _downloaded(self, stage):
        self.stage = stage
        self.status.setText("更新包已校验。关闭更新时，当前未保存的测量会结束。")

    def _complete(self, worker, callback):
        self.worker = None
        if self.cancel_requested:
            if isinstance(worker.result, Path):
                shutil.rmtree(worker.result, ignore_errors=True)
            self.status.setText("更新操作已取消。")
        elif worker.error:
            self.status.setText(worker.error)
        else:
            callback(worker.result)
        worker.deleteLater()
        self._update_controls()
        self.worker_idle.emit()

    def cancel(self):
        if self.worker is not None:
            self.cancel_requested = True
            self.worker.requestInterruption()
            self.cancel_button.setEnabled(False)
            self.status.setText("正在取消，请稍候…")
        else:
            self.discard()
            self.status.setText("已取消这次更新。")
            self._update_controls()

    def discard(self):
        if self.stage is not None:
            shutil.rmtree(self.stage, ignore_errors=True)
            self.stage = None

    def confirm_install(self):
        if self.stage is not None and self.worker is None:
            self.install_requested.emit()

    def handoff(self):
        if self.stage is None:
            return False
        try:
            updates.launch_staged_update(self.stage)
        except OSError as exc:
            self.status.setText(f"无法启动更新程序。{exc}")
            return False
        self.stage = None
        return True

    def show_result(self, result, log):
        if result == "success":
            self.status.setText(f"已更新到 AutoEQ v{__version__}。")
        elif result == "failed":
            self.status.setText("更新未完成。可查看日志后重新检查。")
        if log:
            try:
                path = Path(log).resolve()
                if path.parent == updates.update_cache().resolve() and path.is_file():
                    self.log_button.clicked.connect(lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(str(path))))
                    self.log_button.show()
            except OSError:
                pass
