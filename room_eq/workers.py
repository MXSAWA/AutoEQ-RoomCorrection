"""后台线程：测量与试听播放，避免阻塞界面。"""

from __future__ import annotations

import threading
import time

import numpy as np
import sounddevice as sd
from PySide6.QtCore import QThread, Signal
from scipy.signal import sosfilt

from . import apo, audio, dsp, tuning


class MeasurementWorker(QThread):
    progress = Signal(int)
    level_check_started = Signal(int, int)
    level_check_ready = Signal(object)
    sweep_started = Signal(int, int)
    processing = Signal()
    result_ready = Signal(object)
    error = Signal(str)

    def __init__(self, out_idx: int, in_idx: int | None, params: dict, parent=None):
        super().__init__(parent)
        self.out_idx = out_idx
        self.in_idx = in_idx
        self.params = dict(params)
        self._cancel = threading.Event()
        self._checking_level = bool(params.get("check_only") or not params.get("skip_level_check"))
        self._includes_level_check = self._checking_level

    def cancel(self):
        self._cancel.set()

    def _on_progress(self, pos: int, total: int):
        progress = (self._sweep_index + pos / max(total, 1)) / self._sweep_count
        if self._includes_level_check and not self.params.get("check_only"):
            progress = 0.2 * progress if self._checking_level else 0.2 + 0.8 * progress
        self.progress.emit(round(100 * progress))

    def _check_levels(self, params):
        probe = {**params, "duration": 1.5, "noise_preroll": 0.75, "tail": 0.6}
        readings = []
        for self._sweep_index in range(self._sweep_count):
            if self._cancel.is_set():
                raise audio.MeasurementCancelled()
            probe["channel"] = self._sweep_index
            self.level_check_started.emit(self._sweep_index, self._sweep_count)
            fs, recording, sweep = self._record_channel(probe)
            probe["samplerate"] = fs
            params["samplerate"] = fs
            readings.append(self._level_reading(recording, fs, len(sweep), probe))
        if self._cancel.is_set():
            raise audio.MeasurementCancelled()
        return readings

    @staticmethod
    def _level_reading(recording, fs, sweep_length, params):
        lead = round(params["noise_preroll"] * fs)
        peak = float(np.max(np.abs(recording)))
        noise = dsp.sweep_noise_sample(recording, fs, lead)
        noise_rms = float(np.sqrt(np.mean(np.square(noise, dtype=np.float64))))
        issue = ""
        if not np.isfinite(peak):
            issue = "invalid"
        elif peak > audio.MAX_RECORDING_PEAK:
            issue = "clipped"
        else:
            # Keep part of the tail in the check to cover input latency.
            snr = dsp.sweep_snr(recording, fs, lead, sweep_length + round(0.35 * fs))
            usable = tuning.usable_sweep_bands(snr, params["f0"], min(params["f1"], fs * 0.475))
            if usable < 3:
                issue = "weak" if peak < audio.MIN_RECORDING_PEAK else "noisy"
        return {
            "peak": peak,
            "noise_rms": noise_rms,
            "issue": issue,
        }

    def run(self):
        try:
            params = dict(self.params)
            out_spec = params.get("out_spec")
            out_idx = audio.resolve_device(out_spec, "output") if out_spec else self.out_idx
            if out_idx is None:
                raise RuntimeError("所选输出设备已不可用，请刷新设备列表。")
            max_channels = sd.query_devices(out_idx)["max_output_channels"]
            self._sweep_count = 2 if params.get("stereo") and max_channels >= 2 else 1
            params["output_channels"] = self._sweep_count
            if self._checking_level:
                readings = self._check_levels(params)
                passed = all(not reading["issue"] for reading in readings)
                self.level_check_ready.emit({"readings": readings, "passed": passed})
                if params.get("check_only") or not passed:
                    return
            self._checking_level = False
            responses, impulses, peaks, noise_checks = [], [], [], []
            arrival_difference_ms = None
            for self._sweep_index in range(self._sweep_count):
                if self._cancel.is_set():
                    raise audio.MeasurementCancelled()
                params["channel"] = self._sweep_index
                self.sweep_started.emit(self._sweep_index, self._sweep_count)
                params["timing_probe"] = (
                    bool(params.get("measure_alignment")) and self._sweep_count == 2
                    and self._sweep_index == 0 and not params.get("extra_point")
                )
                fs, rec, sweep = self._record_channel(params)
                if self._cancel.is_set():
                    raise audio.MeasurementCancelled()
                if self._sweep_index + 1 == self._sweep_count:
                    self.processing.emit()
                params["samplerate"] = fs
                f1 = min(float(params["f1"]), fs / 2 * 0.95)
                lead = int(params.get("noise_preroll", 0) * fs)
                if params["timing_probe"]:
                    sweep_end = lead + len(sweep) + int(params.get("tail", 1.5) * fs)
                    arrival_difference_ms = audio.stereo_arrival_difference(rec[sweep_end:], fs)
                    rec = rec[:sweep_end]
                if lead:
                    check = dsp.sweep_snr(rec, fs, lead, len(sweep))
                    if check is not None:
                        noise_checks.append(check)
                ir = dsp.deconvolve_sweep(rec, sweep, params["f0"], f1, fs)
                peaks.append(float(np.max(np.abs(rec))))
                # 保留声道间相对电平。window_ir 的峰值归一化仅用于加窗，
                # 这里恢复卷积幅度后按能量合成，避免相干叠加产生假凹陷。
                peak = float(np.max(np.abs(ir)))
                impulse = dsp.window_ir(ir, fs) * peak
                f, mag = dsp.magnitude_response(impulse, fs)
                impulses.append(impulse.astype(np.float32))
                responses.append(mag)
            combined_db = 10 * np.log10(np.mean(np.square(responses), axis=0) + 1e-24)
            db = dsp.normalize_db(f, combined_db)
            reference_db = float(combined_db[0] - db[0])
            channel_db = 20 * np.log10(np.asarray(responses) + 1e-12) - reference_db
            clip = max(peaks) if max(peaks) > audio.MAX_RECORDING_PEAK else min(peaks)
            snr = None
            if len(noise_checks) == self._sweep_count:
                snr = (noise_checks[0][0], np.min([values for _, values in noise_checks], axis=0))
            self.result_ready.emit(
                {
                    "fs": fs,
                    "f": f,
                    "raw_db": db,
                    "capture_reference_db": reference_db,
                    "channel_db": channel_db,
                    "impulses": impulses,
                    "channel_peaks": peaks,
                    "snr": snr,
                    "clip": clip,
                    "channels": self._sweep_count,
                    "arrival_difference_ms": arrival_difference_ms,
                    "extra_point": params.get("extra_point", False),
                    "repeat_primary": params.get("repeat_primary", False),
                    "point_index": params.get("point_index", 0),
                    "mobile_capture": params.get("mobile") is not None,
                    "setup": params.get("setup"),
                    "demo": False,
                    "verify": bool(self.params.get("verify")),
                    "duration": self.params.get("duration", 10.0),
                    "f0": self.params["f0"],
                    "f1": f1,
                }
            )
        except audio.MeasurementCancelled:
            self.error.emit("电平检查已取消" if self._checking_level else "测量已取消")
        except Exception as exc:  # noqa: BLE001 - 后台线程需要兜底并回报
            phase = "电平检查" if self._checking_level else "测量"
            self.error.emit(f"{phase}失败：{exc}")

    def _record_channel(self, params):
        for attempt in range(3):
            if self._cancel.is_set():
                raise audio.MeasurementCancelled()
            try:
                return audio.measure(
                    self.out_idx, self.in_idx, params,
                    progress_cb=self._on_progress, cancel_event=self._cancel,
                )
            except audio.MeasurementCancelled:
                raise
            except Exception:
                if attempt == 2 or params.get("mobile") is not None:
                    raise
                if self._cancel.wait(1.5):
                    raise audio.MeasurementCancelled()


class ElevationPreview:
    """Filter stereo samples with recent input history and crossfade when the curve moves."""

    def __init__(self, fs, position):
        self.fs = fs
        self._position = position
        self._sections = self._coefficients(position)
        self._history = np.zeros((max(1, round(fs * 0.012)), 2), dtype=np.float32)
        self._fade_frames = max(1, round(fs * 0.008))

    def _coefficients(self, position):
        return [band.coefficients(self.fs) for band in tuning.elevation_filters(position)
                if band.frequency < self.fs / 2]

    def clear_history(self):
        self._history.fill(0)

    def apply(self, samples, position):
        count = len(samples)
        source = np.concatenate((self._history, samples))
        self._history[:] = source[-len(self._history):]
        previous = self._sections
        if position != self._position:
            self._sections = self._coefficients(position)
            self._position = position
        if not previous and not self._sections:
            return
        result = sosfilt(self._sections, source, axis=0)[-count:] if self._sections else source[-count:].copy()
        if previous is not self._sections:
            fade = min(count, self._fade_frames)
            prefix = source[:len(self._history) + fade]
            tail = sosfilt(previous, prefix, axis=0)[-fade:] if previous else prefix[-fade:]
            alpha = np.linspace(0, 1, fade + 1)[1:, None]
            result[:fade] = (1 - alpha) * tail + alpha * result[:fade]
        np.clip(result, -1, 1, out=samples)


class PlayWorker(QThread):
    """回调式播放：支持进度查询、拖动定位、循环与指定输出设备。"""

    play_done = Signal()
    play_error = Signal(str)

    def __init__(
        self,
        data: np.ndarray,
        fs: float,
        device: int | None = None,
        start_frame: int = 0,
        loop: bool = False,
        parent=None,
        *,
        stereo_gains=(1.0, 1.0),
        elevation=0,
    ):
        super().__init__(parent)
        self.data = np.ascontiguousarray(data, dtype=np.float32)
        if self.data.ndim == 1:
            self.data = self.data[:, None]
        self.fs = float(fs)
        self.device = device
        self.loop = loop
        self._lock = threading.Lock()
        self._pos = max(0, min(int(start_frame), max(len(self.data) - 1, 0)))
        self._stop = threading.Event()
        self._stream = None
        self._fade_source = None
        self._fade_frames = max(1, int(self.fs * 0.02))
        self._fade_remaining = 0
        self._stereo_gains = self._stereo_target = stereo_gains
        self._elevation_target = elevation
        self._elevation = ElevationPreview(self.fs, elevation) if self.data.shape[1] == 2 else None

    def set_position_effect(self, gains, elevation):
        with self._lock:
            self._stereo_target = gains
            self._elevation_target = elevation

    def switch_data(self, data, stereo_gains=None, elevation=0):
        """在当前位置交叉淡化切换 A/B，保留声道与播放进度。"""
        data = np.ascontiguousarray(data, dtype=np.float32)
        if data.ndim == 1:
            data = data[:, None]
        with self._lock:
            if data.shape != self.data.shape:
                return False
            self._fade_source = self.data
            self.data = data
            self._fade_remaining = self._fade_frames
            if stereo_gains is not None:
                self._stereo_target = stereo_gains
            self._elevation_target = elevation
        return True

    def total(self) -> int:
        return len(self.data)

    def position(self) -> int:
        with self._lock:
            return self._pos

    def seek(self, frame: int) -> None:
        with self._lock:
            self._pos = max(0, min(int(frame), max(len(self.data) - 1, 0)))
            if self._elevation is not None:
                self._elevation.clear_history()

    def stop(self):
        self._stop.set()
        stream = self._stream
        if stream is not None:
            try:
                stream.abort()
            except Exception:
                pass

    def _callback(self, outdata, frames, time_info, status):
        outdata.fill(0)
        if self._stop.is_set():
            raise sd.CallbackStop
        with self._lock:
            data = self.data
            total = len(data)
            p = self._pos
            outdata.fill(0)
            if total == 0:
                raise sd.CallbackStop
            n = frames if self.loop else min(frames, total - p)
            indices = (p + np.arange(n)) % total
            outdata[:n] = data[indices]
            if self._fade_source is not None:
                alpha = np.clip((self._fade_frames - self._fade_remaining + np.arange(n) + 1) / self._fade_frames, 0, 1)[:, None]
                outdata[:n] = self._fade_source[indices] * (1 - alpha) + outdata[:n] * alpha
                self._fade_remaining -= n
                if self._fade_remaining <= 0:
                    self._fade_source = None
            if n and self._elevation is not None:
                self._elevation.apply(outdata[:n], self._elevation_target)
                if self._stereo_gains != self._stereo_target:
                    ramp = np.linspace(self._stereo_gains, self._stereo_target, n + 1, dtype=np.float32)[1:]
                    outdata[:n] *= ramp
                    self._stereo_gains = self._stereo_target
                elif self._stereo_gains != (1.0, 1.0):
                    outdata[:n] *= self._stereo_gains
            self._pos = (p + n) % total if self.loop else p + n
            if not self.loop and self._pos >= total:
                raise sd.CallbackStop

    def run(self):
        audio.ensure_com_initialized()
        try:
            self._stream = sd.OutputStream(
                device=self.device,
                samplerate=self.fs,
                channels=self.data.shape[1],
                dtype="float32",
                blocksize=1024,
                callback=self._callback,
            )
            self._stream.start()
            while not self._stop.is_set():
                if not self._stream.active:
                    break
                time.sleep(0.05)
            for action in (self._stream.stop, self._stream.close):
                try:
                    action()
                except Exception:
                    pass
            self._stream = None
        except Exception as exc:  # noqa: BLE001
            self._stop.set()
            self.play_error.emit(str(exc))
            return
        self.play_done.emit()


class PrepareWorker(QThread):
    """后台准备播放数据：重采样到设备采样率 + 应用校正 FIR + 响度对齐。"""

    ready = Signal(object)
    failed = Signal(str)

    def __init__(self, data: np.ndarray, fs_in: float, fs_out: float, h=None, parent=None, filters=(), *, perceptual=False,
                 room_filters=None, force_stereo=False, delay_ms=(0, 0), trim_db=(0, 0), polarity=(1, 1)):
        super().__init__(parent)
        self.data = np.asarray(data, dtype=np.float64)
        self.fs_in = float(fs_in)
        self.fs_out = float(fs_out)
        self.h = h
        self.filters = tuple(filters)
        self.room_filters = tuple(room_filters) if room_filters is not None else None
        self.perceptual = perceptual
        self.force_stereo = force_stereo
        self.delay_ms, self.trim_db, self.polarity = delay_ms, trim_db, polarity

    def run(self):
        try:
            self.ready.emit(dsp.prepare_audition_pair(
                self.data, self.fs_in, self.fs_out, self.h, self.filters, include_room=True, perceptual=self.perceptual,
                room_filters=self.room_filters, force_stereo=self.force_stereo,
                delay_ms=self.delay_ms, trim_db=self.trim_db, polarity=self.polarity,
            ))
        except Exception as exc:  # noqa: BLE001
            self.failed.emit(str(exc))


class ApplyWorker(QThread):
    """后台原子更新独立 EQ 配置，不重启音频服务。"""

    done = Signal(object)

    def __init__(self, graphic_line: str, preamp: float, enabled: bool = True, reload: bool = False, parent=None,
                 *, expected_eq: dict | None = None):
        super().__init__(parent)
        self.graphic_line = graphic_line
        self.preamp = preamp
        self.enabled = enabled
        self.reload = reload
        self.expected_eq = expected_eq

    def run(self):
        try:
            result = apo.apply_correction(self.graphic_line, self.preamp, self.enabled, self.reload,
                                          expected_eq=self.expected_eq)
        except Exception as exc:  # noqa: BLE001
            result = {"ok": False, "message": str(exc)}
        self.done.emit(result)


class HelperSetupWorker(QThread):
    """一次性启用独立配置实时接入（会弹一次 UAC）。"""

    done = Signal(object)

    def __init__(self, config_path: str, parent=None):
        super().__init__(parent)
        self.config_path = config_path

    def run(self):
        try:
            result = apo.setup_helper(self.config_path)
        except Exception as exc:  # noqa: BLE001
            result = {"ok": False, "message": str(exc)}
        self.done.emit(result)
