"""One phone, one temporary LAN endpoint. Audio is kept in memory only."""

from __future__ import annotations

import ipaddress
import json
import math
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import secrets
from socketserver import TCPServer
import ssl
import threading
import time
from typing import Callable

import numpy as np


_NETWORKS = tuple(map(ipaddress.ip_network, ("127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))
_ACTIONS = {"level", "main", "left", "right", "cancel", "tune", "a", "b", "stop", "apply", "verify"}
_WEB = Path(__file__).with_name("mobile_web")
_STATIC = {"index.html": "text/html", "style.css": "text/css",
           "app.js": "text/javascript", "microphone.js": "text/javascript", "recorder.js": "text/javascript"}
_PERMISSION_STATES = ("denied", "starting", "noaudio", "unavailable")
_HEARTBEAT = 8.0
_UPLOAD = 25.0


def is_local(host):
    address = ipaddress.ip_address(host)
    return any(address in network for network in _NETWORKS)


class _Rejected(Exception):
    def __init__(self, status=400, reason="请求格式不正确"):
        super().__init__(reason)
        self.status = status


class MobileServer:
    """Coordinates the Qt event loop, measurement worker, and HTTPS requests."""

    def __init__(self, host: str, context: ssl.SSLContext, on_action: Callable[[str], None]):
        if not is_local(host):
            raise ValueError("请选择电脑的局域网 IPv4 地址。")
        self._host = host
        self._context = context
        self._on_action = on_action
        self._cv = threading.Condition()
        self._http = None
        self._code = secrets.token_urlsafe(32)
        self.pair_number = f"{secrets.randbelow(1000000):06d}"
        self._session = None
        self._deadline = math.inf
        self._snapshot = {}
        self._info = None
        self._job = None
        self._pcm = None
        self._next_action = 0.0
        self._next_stop = 0.0
        self._progress = 0
        self._approved = False
        self.permission = ""
        self.reason = ""

    @property
    def port(self):
        with self._cv:
            return self._http.server_port if self._http else 0

    @property
    def remaining(self):
        with self._cv:
            if not self._http or self._info:
                return 0
            return max(0, math.ceil(self._deadline - time.monotonic()))

    @property
    def stage(self):
        with self._cv:
            if self.expired:
                return "expired"
            if self._session:
                return "ready" if self._info else "paired"
            return ("waiting", "tcp", "tls", "page")[self._progress]

    def _advance(self, step):
        with self._cv:
            self._progress = max(step, self._progress)

    def renew(self):
        """Rotate the invitation only. The TLS identity and listener stay in place."""
        with self._cv:
            if not self._http or self._job or self._approved:
                raise RuntimeError("当前连接不能重新配对，请先断开手机。")
            self._expire()
            self._snapshot = {}
            self._progress = 0
            self.reason = ""
            self._code = secrets.token_urlsafe(32)
            self.pair_number = f"{secrets.randbelow(1000000):06d}"
            self._deadline = time.monotonic() + 300
            return f"https://{self._http.authority}/#{self._code}"

    def start(self) -> str:
        with self._cv:
            if self._http or not self._code:
                raise RuntimeError("请创建新的手机连接。")
            self._http = _Service(self)
            self._deadline = time.monotonic() + 300
            threading.Thread(target=self._http.serve_forever, args=(.1,), daemon=True).start()
            return f"https://{self._http.authority}/#{self._code}"

    def close(self):
        with self._cv:
            http, self._http = self._http, None
            self._expire()
        if http:
            # Revoke tokens and wake the worker immediately. Never wait for the
            # HTTP accept loop (or TLS clients) in the Qt event thread.
            threading.Thread(target=http.stop, daemon=True).start()

    def _expire(self):
        self._deadline = 0
        self._code = self._session = self._info = self._job = self._pcm = None
        self.permission = ""
        self._cv.notify_all()

    @property
    def expired(self) -> bool:
        with self._cv:
            if self._deadline and time.monotonic() >= self._deadline:
                self._expire()
            return not self._deadline

    @property
    def paired(self) -> bool:
        with self._cv:
            return not self.expired and self._session is not None

    @property
    def info(self) -> dict | None:
        with self._cv:
            return dict(self._info) if self.paired and self._info else None

    def update(self, snapshot: dict):
        with self._cv:
            if snapshot.get("approved"):
                self._approved = True
            self._snapshot = dict(snapshot)

    def _wait(self, done, cancel, timeout):
        end = time.monotonic() + timeout
        with self._cv:
            while True:
                if cancel.is_set():
                    raise RuntimeError("已取消手机测量。")
                if not self.paired:
                    raise RuntimeError("手机已断开，请重新扫码。")
                if done():
                    return
                if time.monotonic() >= end:
                    raise RuntimeError("等待手机录音超时，请保持手机亮屏并检查网络。")
                self._cv.wait(.1)

    def capture(self, seconds: float, play: Callable[[], None], cancel: threading.Event) -> np.ndarray:
        """Do not play a sample until the phone confirms recording has begun."""
        if not 0 < seconds <= 48:
            raise ValueError("手机测量时长无效。")
        with self._cv:
            if not self.info:
                raise RuntimeError("请先在手机上启用麦克风。")
            if self._job:
                raise RuntimeError("已有手机录音正在进行。")
            self._job = {"id": secrets.token_urlsafe(16), "phase": "start", "seconds": seconds + 12}
        try:
            self._wait(lambda: self._job["phase"] == "recording", cancel, 8)
            play()
            with self._cv:
                if not self.paired:
                    raise RuntimeError("录音期间手机已断开，请重新扫码。")
                self._job["phase"] = "stop"
                self._wait(lambda: self._pcm is not None or self._job.get("failed"), cancel,
                           _UPLOAD + _HEARTBEAT)
                if self._job.get("failed"):
                    raise RuntimeError("手机录音上传失败，请检查网络并重新测量。")
                return self._pcm
        finally:
            with self._cv:
                self._job = self._pcm = None

    def _authorize(self, path, auth):
        key = self._code if path == "/pair" else self._session
        if self.expired or not key or not auth.isascii() or not secrets.compare_digest(auth, "Bearer " + key):
            raise _Rejected(401, "连接无效或已过期，请在电脑上重新生成二维码。")

    def _check_job(self, job_id, phase):
        if not self._job or self._job["id"] != job_id or self._job["phase"] != phase:
            raise _Rejected(409, "该录音任务已结束或发生变化。")

    def _check_upload(self, path, auth, length):
        # Verify size and task ID *before* allocating space for a recording.
        with self._cv:
            self._authorize(path, auth)
            self._check_job(path[5:], "stop")
            duration = length / 4 / self._info["rate"]
            if length % 4 or duration > self._job["seconds"] + .1:
                raise _Rejected(413, "手机录音长度或格式不正确。")
            if duration < (self._job["seconds"] - 12) * .9:
                raise _Rejected(400, "手机录音不完整，请保持页面在前台。")
            if self._pcm is not None or self._job.get("uploading"):
                raise _Rejected(409, "录音已提交。")
            self._job["uploading"] = True
            self._deadline = time.monotonic() + _UPLOAD

    def _upload_failed(self, path):
        with self._cv:
            if self._job and self._job["id"] == path[5:]:
                self._job["failed"] = True
                self._deadline = time.monotonic() + _HEARTBEAT
                self._cv.notify_all()

    def _request(self, path, auth, data):
        with self._cv:
            self._authorize(path, auth)
            now = time.monotonic()
            if path == "/pair":
                self._code = None
                self._session = secrets.token_urlsafe(32)
                # A system microphone prompt can suspend browser timers. Keep
                # the original invitation deadline until live samples arrive.
                return {"token": self._session, "number": self.pair_number}
            if path == "/poll":
                if self._info and (not self._job or not self._job.get("uploading")):
                    self._deadline = now + _HEARTBEAT
                capture = None
                if self._job:
                    capture = {key: self._job[key] for key in ("id", "seconds", "phase")}
                return {**self._snapshot, "capture": capture}
            if path == "/permission":
                if self._info:
                    raise _Rejected(409, "麦克风已启用。")
                state = data.get("state")
                if state not in _PERMISSION_STATES:
                    raise _Rejected()
                self.permission = state
            elif path == "/ready":
                info = {k: data.get(k) for k in ("rate", "device", "processing")}
                if info["rate"] not in (44100, 48000):
                    raise _Rejected(400, "手机录音只支持 44.1 或 48 kHz。")
                info["rate"] = int(info["rate"])
                for name in ("device", "processing"):
                    label = info[name]
                    if not isinstance(label, str) or len(label) > 120 or not label.isprintable():
                        raise _Rejected()
                if self._info and info != self._info:
                    raise _Rejected(409, "录音设置已变化，请重新扫码。")
                if not self._info:
                    self._info = info
                    self.permission = ""
                    self._deadline = now + _HEARTBEAT
            elif path == "/action":
                action = data.get("action")
                if (not isinstance(action, str) or action not in _ACTIONS
                        or action not in self._snapshot.get("actions", [])):
                    raise _Rejected(409, "当前不可执行该操作，请检查电脑提示。")
                if action in ("cancel", "stop"):
                    if now < self._next_stop:
                        raise _Rejected(429, "已请求停止，请稍候。")
                    self._next_stop = now + .3
                else:
                    if self._job or now < self._next_action:
                        raise _Rejected(429, "正在执行上一步，请稍候。")
                    self._next_action = now + .6
                self._on_action(action)
            elif path == "/started":
                self._check_job(data.get("id"), "start")
                self._job["phase"] = "recording"
                self._cv.notify_all()
            elif path.startswith("/pcm/"):
                self._check_job(path[5:], "stop")
                self._pcm = data
                self._deadline = now + _HEARTBEAT
                self._cv.notify_all()
            elif path == "/disconnect":
                if data.get("reason") == "microphone":
                    self.reason = "手机未授权麦克风。请在系统浏览器的站点权限中允许录音，再重新扫码。"
                elif data.get("reason") == "background":
                    self.reason = "手机页面离开前台。请保持亮屏，重新扫码。"
                elif data.get("reason") == "input":
                    self.reason = "手机录音输入已变化。请检查麦克风和蓝牙连接，重新配对并测量主听位。"
                elif data.get("reason") == "interrupted":
                    self.reason = "手机录音中断。请结束通话或其他录音，重新配对并测量主听位。"
                self._expire()
            else:
                raise _Rejected(404, "未知操作")
            return {}


class _Service(ThreadingHTTPServer):
    """Bound concurrency, including during TLS negotiation."""

    allow_reuse_address = False
    # HTTPServer's server_bind does a potentially blocking reverse DNS lookup.
    server_bind = TCPServer.server_bind

    def __init__(self, mobile):
        self.mobile = mobile
        self.slots = threading.BoundedSemaphore(10)
        super().__init__((mobile._host, 0), _Handler)
        self.server_port = self.server_address[1]
        self.authority = "%s:%d" % self.server_address

    def stop(self):
        self.shutdown()
        self.server_close()

    def verify_request(self, request, address):
        return is_local(address[0]) and self.slots.acquire(blocking=False)

    def process_request_thread(self, request, client_address):
        try:
            self.mobile._advance(1)
            request.settimeout(5)
            with self.mobile._context.wrap_socket(request, server_side=True) as tls:
                self.mobile._advance(2)
                self.finish_request(tls, client_address)
        except OSError:
            pass  # Connections are routinely closed by the phone or at shutdown.
        finally:
            request.close()
            self.slots.release()


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, status, body, mime="application/json"):
        self.send_response_only(status)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Content-Type", mime + "; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Permissions-Policy", "microphone=(self)")
        self.send_header("Content-Security-Policy", "default-src 'self'; worker-src 'self'; "
                         "frame-ancestors 'none'; object-src 'none'; base-uri 'none'")
        if status >= 400:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        self.wfile.write(body)

    def _origin(self):
        if (self.headers.get("Host") != self.server.authority
                or self.headers.get("Origin") not in (None, "https://" + self.server.authority)
                or "Transfer-Encoding" in self.headers
                or len(self.headers.get_all("Content-Length", [])) > 1):
            raise _Rejected(403, "请求来源或格式不正确。")

    def do_GET(self):
        try:
            self._origin()
            filename = "index.html" if self.path == "/" else self.path[1:]
            if filename not in _STATIC or self.headers.get("Content-Length", "0") != "0":
                raise _Rejected(404, "页面不存在")
            body = (_WEB / filename).read_bytes()
            if filename == "index.html":
                self.server.mobile._advance(3)
            self._send(200, body, _STATIC[filename])
        except _Rejected as exc:
            self._send(exc.status, json.dumps({"error": str(exc)}).encode())

    def do_POST(self):
        unread = 0
        try:
            self._origin()
            auth = self.headers.get("Authorization", "")
            mobile = self.server.mobile
            size = self.headers.get("Content-Length", "0")
            if not size.isascii() or not size.isdigit() or len(size) > 9:
                raise _Rejected()
            unread = length = int(size)
            # On expired invitations the error path must still drain small
            # permission payloads, or Windows may reset TLS before the 401.
            with mobile._cv:
                mobile._authorize(self.path, auth)
            if self.path.startswith("/pcm/"):
                if self.headers.get_content_type() != "application/octet-stream":
                    raise _Rejected(415, "请使用原始 PCM 录音。")
                mobile._check_upload(self.path, auth, length)
                try:
                    raw = self.rfile.read(length)
                    unread = 0
                    if len(raw) != length:
                        raise _Rejected()
                    data = np.frombuffer(raw, dtype="<f4")
                    if not np.isfinite(data).all() or np.max(np.abs(data)) > 4:
                        raise _Rejected(400, "无效的手机音频信号。")
                except (OSError, _Rejected):
                    mobile._upload_failed(self.path)
                    raise
            else:
                if length > 2048:
                    raise _Rejected(413, "请求过大")
                try:
                    raw = self.rfile.read(length)
                    unread = 0
                    data = json.loads(raw) if length else {}
                except (ValueError, RecursionError) as exc:
                    raise _Rejected() from exc
                if not isinstance(data, dict):
                    raise _Rejected()
            result = mobile._request(self.path, auth, data)
            self._send(200, json.dumps(result, allow_nan=False).encode())
        except _Rejected as exc:
            self._send(exc.status, json.dumps({"error": str(exc)}).encode())
            # Closing with unread data can reset a Windows TCP connection before
            # the phone sees the error. Drain small rejected requests only.
            if 0 < unread <= 65536:
                self.connection.settimeout(.2)
                self.rfile.read(unread)
