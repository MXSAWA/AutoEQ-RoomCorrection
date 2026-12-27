"""用两次相同的声学标记把手机录音映射到电脑的播放时钟。"""

from __future__ import annotations

import numpy as np
from scipy.signal import chirp, correlate, resample
from scipy.signal.windows import tukey

_MAX_DRIFT = 0.001  # ±1000 ppm，超出范围视作录音中断或设备切换
_MIN_CORRELATION = 0.18


def _marker(rate: int) -> np.ndarray:
    if not 16000 <= rate <= 192000:
        raise ValueError("手机测量需要 16 至 192 kHz 的采样率。")
    # 降调与主扫频、左右延迟探测的升调相反，降低误匹配。两端淡入淡出。
    duration = 0.12
    frames = round(duration * rate)
    signal = chirp(np.arange(frames) / rate, 6000, duration, 900)
    return (signal * tukey(frames, 0.18)).astype(np.float32)


def _layout(playback, rate):
    marker = _marker(rate)
    samples = np.asarray(playback, dtype=np.float32)
    if samples.ndim == 1:
        samples = samples[:, None]
    if samples.ndim != 2 or samples.size == 0 or not np.isfinite(samples).all():
        raise ValueError("手机测量的播放信号无效。")
    peaks = np.max(np.abs(samples), axis=0)
    if not peaks.any():
        raise ValueError("手机测量缺少有效播放信号。")
    # 标记与测量之间留出衰减时间，电平检查的静音段不混入同步音。
    offset = len(marker) + round(rate * 0.35)
    distance = offset + len(samples) + round(rate * 0.12)
    return samples, peaks, marker, offset, distance


def wrap(playback: np.ndarray, rate: int) -> np.ndarray:
    """在被测声道加入同步标记。原始回放（含底噪采样、尾音和左右探测）保持不变。"""
    samples, peaks, marker, offset, distance = _layout(playback, rate)
    channel = int(np.argmax(peaks))
    marker *= min(0.18, 0.4 * float(peaks[channel]))
    start = round(rate * 0.18)
    end = start + distance
    output = np.zeros((end + len(marker) + round(rate * 0.12), len(peaks)), dtype=np.float32)
    output[start:start + len(marker), channel] = marker
    output[start + offset:start + offset + len(samples)] = samples
    output[end:end + len(marker), channel] = marker
    return output


def _locate(samples, marker):
    correlation = correlate(samples, marker, mode="valid", method="fft")
    index = int(np.argmax(np.abs(correlation)))
    _check_match(samples[index:index + len(marker)], marker)
    return index


def _check_match(match, marker):
    norm = np.sqrt(float(match @ match) * float(marker @ marker))
    # 用局部能量归一化，允许反极性和不同的手机增益，但拒绝纯噪声。
    if norm <= 0 or abs(float(match @ marker)) < _MIN_CORRELATION * norm:
        raise RuntimeError("手机未清晰录到同步音，请保持安静，检查音箱输出和麦克风后重测。")


def align(recording: np.ndarray, rec_rate: int, playback: np.ndarray, rate: int) -> np.ndarray:
    """从单声道手机录音还原原始播放时间轴。playback 必须是不含标记的原始数据。"""
    samples, peaks, _, offset, distance = _layout(playback, rate)
    marker = _marker(rec_rate)
    rec = np.asarray(recording, dtype=np.float32)
    if rec.ndim == 2 and rec.shape[1] == 1:
        rec = rec[:, 0]
    if rec.ndim != 1 or not np.isfinite(rec).all():
        raise RuntimeError("手机录音数据无效，请重新连接。")

    # 两次匹配只需搜索可能的首尾区间，避免长扫频干扰，且不依赖网络往返时间。
    expected = distance * rec_rate / rate
    shortest = int(expected * (1 - _MAX_DRIFT))
    if len(rec) < shortest + len(marker):
        raise RuntimeError("手机录音不完整，请保持页面在前台后重测。")
    start = _locate(rec[:len(rec) - shortest], marker)
    # 用实际首标记（含早期反射）匹配末标记。强反射与直达声接近时，分别匹配
    # 理想信号可能在两条路径之间跳变，从而把反射时差误认成采样时钟漂移。
    end = shortest + _locate(rec[shortest:], rec[start:start + len(marker)])
    _check_match(rec[end:end + len(marker)], marker)
    if abs(end - start - expected) > expected * _MAX_DRIFT + 1:
        raise RuntimeError("手机录音时钟偏差过大或录音中断，请保持手机静止并重测。")

    # 标记起点之间的相同声学路径延迟相消。一次带限重采样同时消除采样率与时钟差，
    # 避免线性插值在高频引入额外衰减。两个切点均落在标记淡入处。
    block = rec[start:end]
    if len(block) != distance:
        block = resample(block, distance)
    if np.count_nonzero(peaks) > 1:
        # 左右探测位于同一段录音中。给两侧保留共同延时，先到的声道也能进入搜索窗。
        offset -= round(0.03 * rate)
    return block[offset:offset + len(samples)].copy()
