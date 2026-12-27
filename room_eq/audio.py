"""音频设备枚举、双工测量与实时频谱采集。"""

from __future__ import annotations

import threading
import time

import numpy as np
import sounddevice as sd

from . import dsp

MIN_RECORDING_PEAK = 0.02
MAX_RECORDING_PEAK = 0.98


class MeasurementCancelled(Exception):
    """用户取消测量。"""


def list_devices():
    """返回 (设备列表, 主机 API 列表)。"""
    return sd.query_devices(), sd.query_hostapis()


def identity_name(name: str) -> str:
    """保留型号数字，避免把 USB 1/USB 2 等不同设备误认为同一台。"""
    return "".join(ch for ch in str(name).casefold() if ch.isalnum())


def device_choices(devices, hostapis, kind: str, show_all: bool = False):
    """输出优先 WASAPI；输入同时保留 MME 兼容接口，不隐藏可用麦克风。"""
    channel_key = "max_output_channels" if kind == "output" else "max_input_channels"
    candidates = [
        {"index": i, "name": str(dev["name"]), "hostapi": str(hostapis[dev["hostapi"]]["name"]),
         "channels": dev[channel_key]}
        for i, dev in enumerate(devices) if dev[channel_key] > 0
    ]
    if show_all:
        return candidates
    aliases = ("microsoft sound mapper", "microsoft 声音映射器", "primary sound", "主声音")
    actual = [item for item in candidates if not item["name"].casefold().startswith(aliases)]
    candidates = actual or candidates
    if kind == "input":
        compatible = [item for item in candidates if "mme" in item["hostapi"].casefold() or "wasapi" in item["hostapi"].casefold()]
        if compatible:
            selected = sorted(compatible, key=lambda item: 0 if "mme" in item["hostapi"].casefold() else 1)
            for item in candidates:
                if item not in compatible and not any(identity_name(prev["name"]) == identity_name(item["name"]) and prev["hostapi"] != item["hostapi"] for prev in selected):
                    selected.append(item)
            return selected
    wasapi = [item for item in candidates if "wasapi" in item["hostapi"].casefold()]
    if wasapi:
        return wasapi
    rank = lambda item: (0 if "directsound" in item["hostapi"].casefold() else 1 if "mme" in item["hostapi"].casefold() else 2)
    selected = []
    for item in sorted(candidates, key=rank):
        # 仅隐藏其他 API 下的同名副本，不隐藏同一 API 下的同名端点。
        if any(identity_name(prev["name"]) == identity_name(item["name"]) and prev["hostapi"] != item["hostapi"] for prev in selected):
            continue
        selected.append(item)
    return selected


def default_pair():
    """优先取 WASAPI 的默认输入/输出设备；失败则退回全局默认。"""
    hostapis = sd.query_hostapis()
    wasapi = next((api for api in hostapis if "wasapi" in str(api.get("name", "")).lower()), {})
    defaults = sd.default.device
    inp, out = (defaults, defaults) if isinstance(defaults, int) else defaults
    selected = []
    for kind, fallback in (("output", out), ("input", inp)):
        idx = wasapi.get(f"default_{kind}_device", -1)
        if idx is None or idx < 0:
            idx = fallback
        selected.append(int(idx) if idx is not None and int(idx) >= 0 else None)
    return tuple(selected)


def device_samplerate(idx: int) -> int:
    info = sd.query_devices(idx)
    rate = info.get("default_samplerate") or 48000
    return int(rate)


def measurement_samplerate(out_idx: int, in_idx: int, requested=None, output_channels=1) -> int:
    """使用双方都支持的采样率；仅检查设置，不开启麦克风或播放声音。"""
    rates = [requested] if requested else [device_samplerate(out_idx), device_samplerate(in_idx), 48000, 44100, 32000, 16000]
    errors = []
    for rate in dict.fromkeys(int(value) for value in rates):
        try:
            sd.check_input_settings(device=in_idx, channels=1, dtype="float32", samplerate=rate)
            sd.check_output_settings(device=out_idx, channels=output_channels, dtype="float32", samplerate=rate)
            return rate
        except (sd.PortAudioError, ValueError) as exc:
            errors.append(str(exc))
    raise RuntimeError("当前音箱与麦克风没有共同支持的采样率，请在输入列表选择『兼容 MME』后重试。" + (f"（{errors[-1]}）" if errors else ""))


def probe_output(idx: int, fs: int) -> bool:
    """探测输出设备当前是否可用（用于音频服务重启后等待恢复）。"""
    try:
        with sd.OutputStream(device=idx, samplerate=fs, channels=1, dtype="float32", blocksize=1024):
            return True
    except Exception:
        return False


def ensure_com_initialized() -> bool:
    """确保当前线程已初始化 COM。

    PortAudio 的 WASAPI 后端依赖调用线程的 COM 环境：在主线程之外
    （例如后台线程）打开/启动音频流时，如果该线程没有初始化 COM，
    Pa_StartStream 会失败并报 'WdmSyncIoctl ... DeviceIoControl' 错误。
    """
    try:
        import ctypes

        hr = ctypes.windll.ole32.CoInitializeEx(None, 0)  # COINIT_MULTITHREADED
        return hr in (0, 1)  # S_OK / S_FALSE
    except Exception:
        return False


def normalize_name(name: str) -> str:
    """设备名归一化：忽略大小写、数字编号、空格与标点。

    Windows 在音频服务重启后可能把设备名从 "扬声器" 变成 "扬声器 1"，
    归一化后仍能匹配到同一台设备。
    """
    return "".join(
        ch for ch in str(name).lower() if ch.isalnum() and not ch.isdigit()
    )


def resolve_device(spec: dict | None, kind: str) -> int | None:
    """按名称在当前设备表中重新定位设备，返回设备索引或 None。

    spec 形如 {"index": 18, "name": "扬声器 (Realtek(R) Audio)", "hostapi": "Windows WASAPI"}。
    """
    spec = spec or {}
    want_name = str(spec.get("name") or "")
    want_host = str(spec.get("hostapi") or "")
    old_index = spec.get("index")
    devices = sd.query_devices()
    hostapis = sd.query_hostapis()

    def direction_ok(i: int) -> bool:
        info = devices[i]
        return (
            info["max_output_channels"] > 0
            if kind == "output"
            else info["max_input_channels"] > 0
        )

    def host_of(i: int) -> str:
        return str(hostapis[devices[i]["hostapi"]]["name"])

    if want_name:
        norm = identity_name(want_name)
        same_host = [
            i for i in range(len(devices))
            if direction_ok(i) and (not want_host or host_of(i) == want_host)
        ]
        exact = [i for i in same_host if devices[i]["name"] == want_name]
        if old_index in exact:
            return old_index
        if len(exact) == 1:
            return exact[0]
        matches = [i for i in same_host if identity_name(devices[i]["name"]) == norm]
        if len(matches) == 1:
            return matches[0]
        # 有名称却无法找到时，旧编号可能已被另一台设备占用，不能自动切过去。
        return None
    if isinstance(old_index, int) and 0 <= old_index < len(devices) and direction_ok(old_index):
        return old_index
    return None


def _open_with_retry(kind: str, idx: int, fs: int, spec: dict | None, callback, channels=1):
    """打开输入/输出流；失败时重新解析设备并重试（应对音频服务重启后的枚举变化）。"""
    last_error = None
    for _ in range(4):
        try:
            if kind == "output":
                stream = sd.OutputStream(
                    device=idx, samplerate=fs, channels=channels, dtype="float32",
                    blocksize=1024, callback=callback,
                )
            else:
                stream = sd.InputStream(
                    device=idx, samplerate=fs, channels=1, dtype="float32",
                    blocksize=1024, callback=callback,
                )
            return stream, idx, fs
        except sd.PortAudioError as exc:
            last_error = exc
        time.sleep(0.8)
        if spec:
            new_idx = resolve_device(spec, kind)
            if new_idx is None:
                raise RuntimeError("原设备已经断开或接口变更，请刷新设备列表后重试。")
            idx = new_idx
    if last_error is not None:
        raise last_error
    raise RuntimeError(f"无法打开{kind}设备")


TIMING_CHANNELS = (0, 1, 1, 0)


def timing_signal(fs):
    """Identical probes for left and right, with room for the recorded tail."""
    signal = dsp.exponential_sweep(fs, 1200, min(8500, fs * .4), .055, 1, fade=.008)
    return signal, round(.22 * fs), round(.40 * fs)


def stereo_arrival_difference(recording, fs):
    """Measure right minus left in ms within a single input/output capture."""
    from scipy.signal import correlate

    signal, spacing, tail = timing_signal(fs)
    size = spacing * len(TIMING_CHANNELS) + tail
    if len(recording) != size:
        return None
    recording = np.asarray(recording, dtype=float)
    correlated = np.abs(correlate(recording, signal.astype(float), mode="valid", method="fft"))
    starts = np.arange(len(TIMING_CHANNELS)) * spacing
    search = round(.30 * fs)
    envelopes = np.array([correlated[start:start + search] for start in starts])
    best = int(np.argmax(np.min(envelopes, axis=0)))
    # A channel can arrive earlier or later than the capture's shared latency.
    # Build the initial anchor from all four probes with a tolerance for that difference.
    if np.min(envelopes[:, best]) < .25 * np.min(envelopes.max(axis=1)):
        best = int(np.argmax(envelopes[0]))
    radius = round(.020 * fs)
    arrivals = []
    signal_energy = float(signal @ signal)
    for start in starts:
        lo = max(1, start + best - radius)
        hi = min(len(correlated) - 1, start + best + radius + 1)
        index = lo + int(np.argmax(correlated[lo:hi]))
        match = recording[index:index + len(signal)]
        if correlated[index] < .16 * np.sqrt(signal_energy * np.dot(match, match)) or np.max(np.abs(match)) < .0004:
            return None
        before, peak, after = correlated[index - 1:index + 2]
        curvature = 2 * (2 * peak - before - after)
        fraction = (after - before) / curvature if curvature > 0 else 0
        arrivals.append((index - start + fraction) * 1000 / fs)
    differences = arrivals[1] - arrivals[0], arrivals[2] - arrivals[3]
    if abs(differences[0] - differences[1]) > .18 or max(map(abs, differences)) > 18:
        return None
    return round(sum(differences) / 2, 3)


def _mobile_output_rate(out_idx, requested, channels):
    rates = [requested] if requested else [device_samplerate(out_idx), 48000, 44100]
    for rate in dict.fromkeys(rates):
        if 44100 <= rate <= 192000:
            try:
                sd.check_output_settings(device=out_idx, channels=channels, dtype="float32", samplerate=rate)
                return rate
            except (sd.PortAudioError, ValueError):
                continue
    raise RuntimeError("手机测量需要支持 44.1 至 192 kHz 的音箱输出。")


def _mobile_record(server, out_idx, params, fs, playback, progress_cb, cancel):
    from . import mobile_sync

    info = server.info
    if not info:
        raise RuntimeError("手机已离线，请重新扫码连接。")
    signal = mobile_sync.wrap(playback, fs)
    cancel = cancel if cancel is not None else threading.Event()

    def play():
        position = 0
        dropout = False

        def write(outdata, frames, timing, status):
            nonlocal position, dropout
            if cancel.is_set():
                raise sd.CallbackAbort
            if status and status.output_underflow and position:
                dropout = True
            count = min(frames, len(signal) - position)
            outdata.fill(0)
            outdata[:count] = signal[position:position + count]
            position += count
            if progress_cb:
                progress_cb(position, len(signal))
            if position == len(signal):
                raise sd.CallbackStop

        if cancel.is_set() or not server.paired:
            raise MeasurementCancelled()
        stream, _, _ = _open_with_retry("output", out_idx, fs, params.get("out_spec"), write,
                                        channels=signal.shape[1])
        try:
            if cancel.is_set() or not server.paired:
                raise MeasurementCancelled()
            stream.start()
            deadline = time.monotonic() + len(signal) / fs + 5
            while stream.active:
                if cancel.wait(.04) or not server.paired:
                    stream.abort()
                    raise MeasurementCancelled()
                if time.monotonic() > deadline:
                    raise RuntimeError("等待手机测量信号播放结束超时。")
            if dropout or position != len(signal):
                raise RuntimeError("扫频播放中断，请关闭其他音频程序后重试。")
        finally:
            stream.close()
        # Leave room for wireless speaker buffering beyond the audio driver's reported delay.
        if cancel.wait(.45):
            raise MeasurementCancelled()

    try:
        recorded = server.capture(len(signal) / fs, play, cancel)
    except RuntimeError:
        if cancel.is_set():
            raise MeasurementCancelled() from None
        raise
    if cancel.is_set():
        raise MeasurementCancelled()
    if np.max(np.abs(recorded)) > MAX_RECORDING_PEAK:
        raise RuntimeError("手机录音出现削波，请降低音箱音量或扫频电平后重试。")
    return mobile_sync.align(recorded, info["rate"], playback, fs)


def measure(out_idx: int, in_idx: int | None, params: dict, progress_cb=None, cancel_event=None):
    """同步执行扫频测量（在后台线程中调用）。

    返回 (采样率, 录音数组, 扫频信号)。

    说明：PortAudio 的 WASAPI 全双工流不支持输入/输出使用两台不同设备，
    因此这里用一条输出流 + 一条输入流并行工作，两者都以系统混音时钟为基准，
    长时间运行只有可忽略的漂移，去卷积时通过脉冲峰值自动对齐。

    设备编号在音频服务重启后会变化，所以优先按 params 里的
    out_spec / in_spec（设备名 + 主机 API）重新解析，索引只作为兜底。
    """
    ensure_com_initialized()
    out_spec = params.get("out_spec")
    in_spec = params.get("in_spec")
    if out_spec:
        resolved = resolve_device(out_spec, "output")
        if resolved is None:
            raise RuntimeError("所选输出设备已不可用，请刷新设备列表后重新选择。")
        out_idx = resolved
    mobile = params.get("mobile")
    if in_spec and mobile is None:
        resolved = resolve_device(in_spec, "input")
        if resolved is None:
            raise RuntimeError("所选输入设备已不可用，请刷新设备列表后重新选择。")
        in_idx = resolved
    output_channels = params.get("output_channels", 1)
    channel = params.get("channel", 0)
    if mobile is not None:
        fs = _mobile_output_rate(out_idx, params.get("samplerate"), output_channels)
    else:
        fs = measurement_samplerate(out_idx, in_idx, params.get("samplerate"), output_channels)
    f0 = float(params["f0"])
    f1 = min(float(params["f1"]), fs / 2 * 0.95)
    duration = float(params["duration"])
    amplitude = float(params["amplitude"])
    tail = float(params.get("tail", 1.5))

    sweep = dsp.exponential_sweep(fs, f0, f1, duration, amplitude)
    lead = int(params.get("noise_preroll", 0) * fs)
    total = lead + len(sweep) + int(tail * fs)
    out_buf = np.zeros(total, dtype=np.float32)
    out_buf[lead : lead + len(sweep)] = sweep
    if params.get("timing_probe"):
        signal, spacing, tail_frames = timing_signal(fs)
        pulses = np.zeros((out_buf.size + spacing * len(TIMING_CHANNELS) + tail_frames, 2), dtype=np.float32)
        pulses[:out_buf.size, channel] = out_buf
        for index, speaker in enumerate(TIMING_CHANNELS):
            start = out_buf.size + index * spacing
            pulses[start:start + len(signal), speaker] = signal * amplitude * .55
        total = len(pulses)
    else:
        pulses = None
    if mobile is not None:
        if pulses is None:
            pulses = np.zeros((total, output_channels), dtype=np.float32)
            pulses[:, channel] = out_buf
        return fs, _mobile_record(mobile, out_idx, params, fs, pulses, progress_cb, cancel_event), sweep
    rec = np.zeros(total, dtype=np.float32)
    out_pos = {"pos": 0}
    in_pos = {"pos": 0}
    aborted = False

    def _check_cancel():
        nonlocal aborted
        if cancel_event is not None and cancel_event.is_set():
            aborted = True
            raise sd.CallbackAbort

    def out_callback(outdata, frames, time_info, status):
        _check_cancel()
        p = out_pos["pos"]
        n = min(frames, total - p)
        outdata.fill(0)
        if pulses is None:
            outdata[:n, channel] = out_buf[p : p + n]
        else:
            outdata[:n] = pulses[p : p + n]
        out_pos["pos"] += n
        if progress_cb is not None:
            progress_cb(out_pos["pos"], total)

    def in_callback(indata, frames, time_info, status):
        _check_cancel()
        p = in_pos["pos"]
        n = min(frames, total - p)
        rec[p : p + n] = indata[:n, 0]
        in_pos["pos"] += n

    try:
        out_stream, out_idx, fs = _open_with_retry(
            "output", out_idx, fs, out_spec, out_callback, channels=output_channels
        )
    except sd.PortAudioError as exc:
        raise RuntimeError(
            f"无法打开输出设备（音箱）：{exc}。请确认该设备未被其他程序独占，"
            "或刷新设备列表后重试。"
        ) from exc
    try:
        in_stream, in_idx, _ = _open_with_retry("input", in_idx, fs, in_spec, in_callback)
    except sd.PortAudioError as exc:
        try:
            out_stream.close()
        except Exception:
            pass
        raise RuntimeError(
            f"无法打开输入设备（麦克风）：{exc}。请确认麦克风已连接并启用，"
            "可在输入列表改选『兼容 MME』；也请检查 Windows 麦克风隐私设置。"
        ) from exc
    try:
        in_stream.start()
        out_stream.start()
        deadline = time.monotonic() + total / fs + 10.0
        while not aborted and (out_pos["pos"] < total or in_pos["pos"] < total):
            sd.sleep(100)
            if cancel_event is not None and cancel_event.is_set():
                aborted = True
            elif time.monotonic() > deadline or not out_stream.active or not in_stream.active:
                raise RuntimeError("音频流中断或测量超时，请检查设备连接后重试。")
    finally:
        for stream in (out_stream, in_stream):
            try:
                stream.stop()
            except Exception:
                pass
            try:
                stream.close()
            except Exception:
                pass
    if cancel_event is not None and cancel_event.is_set():
        aborted = True
    if aborted:
        raise MeasurementCancelled()
    return fs, rec, sweep


class RtaStream:
    """连续采集麦克风信号，供界面定时快照并绘制实时频谱。"""

    def __init__(self, in_idx: int, buffer_seconds: float = 3.0):
        self.fs = device_samplerate(in_idx)
        self.blocksize = 2048
        self.buf = np.zeros(int(self.fs * buffer_seconds), dtype=np.float32)
        self.pos = 0
        self.lock = threading.Lock()
        self.stream = sd.InputStream(
            device=in_idx,
            samplerate=self.fs,
            channels=1,
            dtype="float32",
            blocksize=self.blocksize,
            callback=self._callback,
        )

    def _callback(self, indata, frames, time_info, status):
        with self.lock:
            b = len(self.buf)
            n = indata.shape[0]
            p = self.pos
            if p + n <= b:
                self.buf[p : p + n] = indata[:, 0]
            else:
                rem = b - p
                self.buf[p:] = indata[:rem, 0]
                self.buf[: n - rem] = indata[rem:, 0]
            self.pos = (p + n) % b

    def start(self):
        ensure_com_initialized()
        self.stream.start()

    def stop(self):
        try:
            self.stream.stop()
        finally:
            self.stream.close()

    def snapshot(self) -> np.ndarray:
        with self.lock:
            return self.buf.copy()
