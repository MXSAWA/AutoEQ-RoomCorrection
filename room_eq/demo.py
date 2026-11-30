"""演示模式：在没有麦克风/音箱时生成一段虚拟房间录音，用于走通全流程。"""

from __future__ import annotations

import numpy as np

from . import dsp


def demo_measurement(
    fs: float = 48000.0,
    f0: float = 20.0,
    f1: float = 20000.0,
    duration: float = 6.0,
    amplitude: float = 0.6,
    tail: float = 1.5,
    seed: int = 7,
):
    """合成一段“音箱播放扫频 + 麦克风录音”的信号。

    虚拟房间特征：若干早期反射、指数衰减混响，以及数个可识别的
    房间共振峰/谷，方便验证校正方向是否正确。
    """
    rng = np.random.default_rng(seed)
    sweep = dsp.exponential_sweep(fs, f0, f1, duration, amplitude)

    ir_len = int(0.9 * fs)
    t = np.arange(ir_len) / fs
    ir = np.zeros(ir_len, dtype=np.float64)
    ir[0] = 1.0
    for delay, db in [(0.011, -4.0), (0.019, -6.0), (0.031, -8.5), (0.047, -10.5), (0.063, -12.5)]:
        idx = int(delay * fs)
        if idx < ir_len:
            ir[idx] += 10 ** (db / 20) * rng.choice(np.array([-1.0, 1.0]))

    start = int(0.07 * fs)
    tail_t = t[start:]
    ir[start:] += 0.06 * np.exp(-tail_t / 0.20) * rng.standard_normal(len(tail_t))

    # 房间声染色：125Hz +6dB 共振、400Hz -7dB 凹陷、3.2kHz 峰、8kHz 谷、高频缓降
    color_f = np.array([20.0, 80.0, 125.0, 200.0, 400.0, 800.0, 2000.0, 3200.0, 8000.0, 10000.0, 20000.0])
    color_g = np.array([0.0, 1.5, 6.0, 2.5, -7.0, 0.0, 1.0, 5.0, -4.0, -3.0, -3.0])
    color = dsp.fir_from_response(color_f, color_g, fs, ntaps=2048)
    ir = dsp.apply_fir(ir, color)

    rec = dsp.fft_convolve(sweep, ir)[: len(sweep) + int(tail * fs)]
    rms = float(np.sqrt(np.mean(rec**2)))
    noise = rng.standard_normal(len(rec)) * (rms / 10 ** (45 / 20))
    rec = rec + noise
    rec = rec / np.max(np.abs(rec)) * 0.9
    return fs, rec.astype(np.float32), sweep
