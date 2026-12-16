"""DSP 核心：扫频信号、去卷积、频谱平滑、校正曲线与 FIR 设计。

本模块只依赖 numpy，全部计算与界面解耦，便于单元测试。
"""

from __future__ import annotations

import numpy as np

DEFAULT_F0 = 20.0
DEFAULT_F1 = 20000.0


def next_pow2(n: int) -> int:
    """返回不小于 n 的 2 的幂（FFT 尺寸）。"""
    if n <= 1:
        return 1
    return 1 << (int(n) - 1).bit_length()


def exponential_sweep(
    fs: float,
    f0: float = DEFAULT_F0,
    f1: float = DEFAULT_F1,
    duration: float = 10.0,
    amplitude: float = 0.6,
    fade: float = 0.05,
) -> np.ndarray:
    """生成对数正弦扫频（Farina 方法）。

    起始频率 f0 到终止频率 f1，时长 duration 秒，首尾做短淡入淡出。
    """
    if not (0 < f0 < f1 <= fs / 2):
        raise ValueError(f"扫频范围无效: f0={f0}, f1={f1}, fs={fs}")
    n = int(round(duration * fs))
    t = np.arange(n) / fs
    t_end = n / fs
    ln = np.log(f1 / f0)
    phase = 2 * np.pi * f0 * t_end / ln * (np.exp(t * ln / t_end) - 1.0)
    s = np.sin(phase).astype(np.float64)
    nf = int(round(fade * fs))
    if nf > 0 and 2 * nf < n:
        env = np.ones(n)
        env[:nf] = np.linspace(0.0, 1.0, nf, endpoint=False)
        env[-nf:] = np.linspace(1.0, 0.0, nf, endpoint=False)
        s *= env
    return (s * amplitude).astype(np.float32)


def inverse_filter(
    sweep: np.ndarray,
    f0: float = DEFAULT_F0,
    f1: float = DEFAULT_F1,
    fs: float = 48000.0,
) -> np.ndarray:
    """指数扫频的逆滤波器（时间反转 + -6 dB/oct 幅度包络）。"""
    n = len(sweep)
    t = np.arange(n) / fs
    env = (f1 / f0) ** (-t / max(t[-1], 1e-12))
    return sweep[::-1] * env


def fft_convolve(x: np.ndarray, h: np.ndarray) -> np.ndarray:
    """FFT 线性卷积，返回长度为 len(x)+len(h)-1 的完整结果。"""
    size = next_pow2(len(x) + len(h) - 1)
    return np.fft.irfft(
        np.fft.rfft(x, size) * np.fft.rfft(h, size), size
    )[: len(x) + len(h) - 1]


def deconvolve_sweep(
    recorded: np.ndarray,
    sweep: np.ndarray,
    f0: float = DEFAULT_F0,
    f1: float = DEFAULT_F1,
    fs: float = 48000.0,
) -> np.ndarray:
    """对完整录音与逆滤波器做线性卷积，保留设备延迟和录音尾音。

    主脉冲位于扫频长度减一再加设备延迟处，由 window_ir 定位截取。
    """
    inv = inverse_filter(sweep, f0, f1, fs)
    return fft_convolve(recorded, inv)


def window_ir(
    ir: np.ndarray,
    fs: float,
    max_len: float = 2.0,
    pre_roll_ms: float = 5.0,
    fade_in_ms: float = 2.0,
    fade_out_ms: float = 80.0,
) -> np.ndarray:
    """从去卷积结果中提取有效脉冲响应：定位峰值、截断并加窗。"""
    ir = np.asarray(ir, dtype=np.float64)
    peak = int(np.argmax(np.abs(ir)))
    start = max(0, peak - int(pre_roll_ms * fs / 1000))
    x = ir[start:]
    keep = int(max_len * fs)
    if len(x) > keep:
        x = x[:keep]
    norm = np.max(np.abs(x))
    if not np.isfinite(norm) or norm <= 0:
        raise ValueError("去卷积结果没有有效能量，请检查麦克风是否开启")
    x = x / norm
    nf_in = int(fade_in_ms * fs / 1000)
    if nf_in > 0:
        x[:nf_in] *= np.linspace(0.0, 1.0, nf_in)
    nf_out = int(fade_out_ms * fs / 1000)
    if 0 < nf_out < len(x):
        x[-nf_out:] *= np.linspace(1.0, 0.0, nf_out)
    return x


def magnitude_response(ir: np.ndarray, fs: float, nfft: int | None = None):
    """脉冲响应的幅度谱，返回 (频率数组, 线性幅度)。"""
    if nfft is None:
        nfft = next_pow2(len(ir))
    h = np.fft.rfft(ir, nfft)
    f = np.fft.rfftfreq(nfft, d=1.0 / fs)
    return f, np.abs(h)


def spectral_decay(impulse, fs, origin, frequencies, times_ms, *, window_ms=320):
    """Measure spectra of successive windows referenced to the original impulse peak."""
    rise = round(0.010 * fs)
    span = round(window_ms * fs / 1000)
    fade = span // 3
    leading = np.hanning(2 * rise + 1)[:rise]
    trailing = np.hanning(2 * fade + 1)[fade + 1:]
    window = np.r_[leading, np.ones(span - fade), trailing]
    shifts = np.rint(np.asarray(times_ms) * fs / 1000).astype(int)
    starts = origin + shifts
    padding = max(0, starts.max() + span - len(impulse))
    data = np.pad(impulse, (rise, padding))
    # Padding cancels the left ramp offset, so time zero keeps the direct peak.
    segments = np.lib.stride_tricks.sliding_window_view(data, len(window))[starts]
    nfft = next_pow2(len(window))
    bins = np.fft.rfftfreq(nfft, 1 / fs)
    magnitude = np.abs(np.fft.rfft(segments * window, n=nfft, axis=1))
    sampled = np.stack([np.interp(frequencies, bins, row) for row in magnitude])
    return 20 * np.log10(np.maximum(sampled, 1e-12))


def smooth_db(f: np.ndarray, mag: np.ndarray, fraction: float = 6.0) -> np.ndarray:
    """分数倍频程平滑（对功率求均值），fraction=6 表示 1/6 oct。"""
    power = np.maximum(np.asarray(mag, dtype=np.float64), 0.0) ** 2
    cdf = np.concatenate(([0.0], np.cumsum(power)))
    ratio = 2.0 ** (0.5 / fraction)
    lo = np.searchsorted(f, f / ratio, side="left")
    hi = np.searchsorted(f, f * ratio, side="right")
    cnt = np.maximum(hi - lo, 1)
    sm = (cdf[hi] - cdf[lo]) / cnt
    if len(sm) > 1:
        sm[0] = sm[1]
    return 10.0 * np.log10(np.maximum(sm, 1e-20))


def normalize_db(f: np.ndarray, db: np.ndarray, f_lo: float = 100.0, f_hi: float = 10000.0) -> np.ndarray:
    """以指定频段的中位数为参考，把曲线整体平移（相对电平）。"""
    db = np.asarray(db, dtype=np.float64)
    mask = (f >= f_lo) & (f <= f_hi)
    ref = float(np.median(db[mask])) if mask.any() else float(np.median(db))
    return db - ref


def sweep_noise_sample(rec, fs, lead):
    return rec[int(0.15 * fs) : lead - int(0.08 * fs)]


def sweep_snr(rec, fs, lead, sweep_samples):
    """Estimate per-third-octave SNR from the silent lead and the sweep recording."""
    from scipy.signal import welch

    noise = sweep_noise_sample(rec, fs, lead)
    signal = rec[lead : lead + sweep_samples]
    if len(noise) < fs * 0.25 or len(signal) < len(noise):
        return None
    size = min(len(noise), int(0.5 * fs))
    freq, noise_power = welch(noise, fs, nperseg=size)
    _, signal_power = welch(signal, fs, nperseg=size)
    centers = 20 * 2 ** (np.arange(31) / 3)
    centers = centers[centers < fs / 2]
    ratios = []
    for center in centers:
        bins = (freq >= center / 2 ** (1 / 6)) & (freq < center * 2 ** (1 / 6))
        noise_band = noise_power[bins].sum()
        excess = max(signal_power[bins].sum() - noise_band, 1e-24)
        ratios.append(10 * np.log10(excess / max(noise_band, 1e-24)))
    return centers, np.asarray(ratios)


def target_curve_db(
    f: np.ndarray,
    tilt_db_per_oct: float = 0.0,
    bass_boost_db: float = 0.0,
    bass_fc: float = 150.0,
    ref_freq: float = 1000.0,
    treble_start_hz: float | None = None,
) -> np.ndarray:
    """目标曲线：可选整体倾斜（dB/oct）和低频补偿（低架式）。"""
    f = np.asarray(f, dtype=np.float64)
    safe = np.maximum(f, 1e-6)
    treble_start = ref_freq if treble_start_hz is None else max(ref_freq, treble_start_hz)
    octaves = np.minimum(0, np.log2(safe / ref_freq)) + np.maximum(0, np.log2(safe / treble_start))
    out = tilt_db_per_oct * octaves
    if bass_boost_db:
        shelf = 1.0 / (1.0 + (f / bass_fc) ** 2)
        reference = 1.0 / (1.0 + (ref_freq / bass_fc) ** 2)
        out = out + bass_boost_db * (shelf - reference)
    return out


def design_correction(
    f: np.ndarray,
    measured_db: np.ndarray,
    target_db: np.ndarray,
    max_boost_db: float = 12.0,
    max_cut_db: float = -18.0,
    f_lo: float = 20.0,
    f_hi: float = 20000.0,
) -> np.ndarray:
    """校正曲线 = 目标 - 实测，限制增益范围，并在频带边缘平滑归零。"""
    corr = np.asarray(target_db, dtype=np.float64) - np.asarray(measured_db, dtype=np.float64)
    corr = np.clip(corr, max_cut_db, max_boost_db)
    if f_lo > 0:
        w = np.clip(np.log2(np.maximum(f, 1e-9) / f_lo), 0.0, 1.0)
        corr *= w
    if f_hi > 0:
        w = np.clip((np.log2(f_hi / np.maximum(f, 1e-9)) + 1.0) / 2.0, 0.0, 1.0)
        corr *= w
    corr[~np.isfinite(corr)] = 0.0
    return corr


def log_level_reference(f, db, f_lo=300.0, f_hi=2000.0):
    """按对数频率取样取中位数，避免高频 FFT 点数主导参考值。"""
    f, db = np.asarray(f, dtype=float), np.asarray(db, dtype=float)
    valid = f > 0
    if not valid.any() or not np.all(np.isfinite(db[valid])):
        raise ValueError("频响没有有效数据")
    lo, hi = max(f_lo, f[valid][0]), min(f_hi, f[-1])
    if hi <= lo:
        lo, hi = f[valid][0], f[-1]
    grid = np.geomspace(lo, hi, 128)
    return float(np.median(np.interp(np.log(grid), np.log(f[valid]), db[valid])))


def normalize_log_db(f, db, f_lo=300.0, f_hi=2000.0):
    return np.asarray(db, dtype=float) - log_level_reference(f, db, f_lo, f_hi)


def mean_power_db(responses, axis=0):
    """Energy-average amplitude curves without assuming coherent summation."""
    return 10 * np.log10(np.mean(10 ** (np.asarray(responses) / 10), axis=axis))


def listening_correction(f, measured_db, target_db, max_boost_db=0.0, max_cut_db=-6.0,
                         f_lo=40.0, f_hi=500.0, strength=0.7, deadband_db=0.8,
                         edge_octaves=1.0):
    """保守听音校正：宽带平滑、小偏差不动、深陷不补、频带外归零。

    参数为本应用的保守起点，不代表经过主观听音验证的通用最优值。
    """
    f = np.asarray(f, dtype=float)
    error = np.asarray(target_db, dtype=float) - np.asarray(measured_db, dtype=float)
    if f.shape != error.shape or not np.all(np.isfinite(error)) or np.any(np.diff(f) <= 0):
        raise ValueError("校正数据必须有限且频率严格递增")
    valid = f > 0
    out = np.zeros_like(f)
    if valid.sum() < 2 or f_hi <= f_lo or strength <= 0:
        return out
    log_f = np.log2(f[valid])
    grid = np.linspace(log_f[0], log_f[-1], max(64, int((log_f[-1] - log_f[0]) * 48) + 1))
    residual = np.interp(grid, log_f, error[valid])

    def blur(width_oct):
        sigma = width_oct / 2.355 / (grid[1] - grid[0])
        radius = max(1, int(np.ceil(3 * sigma)))
        kernel = np.exp(-0.5 * (np.arange(-radius, radius + 1) / sigma) ** 2)
        kernel /= kernel.sum()
        return np.convolve(np.pad(residual, radius, mode="edge"), kernel, mode="valid")

    fine, broad = blur(1 / 3), blur(1.0)
    blend = np.clip((grid - np.log2(500.0)) / 2.0, 0, 1)
    desired = fine * (1 - blend) + broad * blend
    desired = np.sign(desired) * np.maximum(np.abs(desired) - deadband_db, 0)
    gain = np.interp(log_f, grid, desired) * np.clip(strength, 0, 1)
    gain = np.clip(gain, min(0.0, max_cut_db), min(3.0, max(0.0, max_boost_db)))
    # 未平滑的深陷也禁止提升，防止窄凹陷被平滑掩盖后仍被强补。
    boost_weight = np.clip((6.0 - error[valid]) / 3.0, 0, 1)
    gain = np.where(gain > 0, gain * boost_weight, gain)
    weight = np.clip((log_f - np.log2(f_lo)) / edge_octaves, 0, 1)
    weight *= np.clip((np.log2(f_hi) - log_f) / edge_octaves, 0, 1)
    out[valid] = gain * weight
    return out


def parse_mic_calibration(text):
    """读取常见频率/幅度(dB)校准文本；忽略注释、灵敏度头和第三列相位。"""
    points = []
    for line in text.splitlines():
        parts = line.strip().replace(",", " ").split()
        if len(parts) < 2 or parts[0].startswith(("#", ";", "*")):
            continue
        try:
            frequency, gain = float(parts[0]), float(parts[1])
        except ValueError:
            continue
        if not np.isfinite(frequency) or not np.isfinite(gain) or frequency <= 0 or abs(gain) > 60:
            raise ValueError("校准文件包含无效频率或幅度")
        points.append((frequency, gain))
    if len(points) < 2:
        raise ValueError("校准文件至少需要两个频率/幅度数据点")
    f, gain = np.asarray(points).T
    if np.any(np.diff(f) <= 0):
        raise ValueError("校准文件的频率必须递增且不重复")
    return {"f": f, "db": gain}


def apply_mic_calibration(f, db, calibration=None):
    if calibration is None:
        return np.asarray(db, dtype=float)
    correction = np.interp(np.log(np.maximum(f, 1e-9)), np.log(calibration["f"]), calibration["db"])
    return np.asarray(db, dtype=float) - correction


def spatial_room_response(responses):
    """返回典型频响，以及多测点支持的峰值和凹陷估计。"""
    samples = np.asarray(responses, dtype=float)
    typical = np.median(samples, axis=0)
    if samples.shape[0] == 1:
        return typical, typical, typical
    lower, upper = np.percentile(samples, (25, 75), axis=0)
    return typical, lower, upper


def estimate_room_gain(f, measured_db, target, low_limit, trusted=None):
    lo = max(60.0, low_limit * 1.4)
    if lo >= 220 or f[-1] < 220:
        return 0.0
    grid = np.geomspace(lo, 220, 64)
    if trusted is not None:
        grid = grid[np.interp(grid, f, trusted) > 0.999]
        if len(grid) < 32:
            return 0.0
    observed = np.interp(grid, f, measured_db - target)
    return float(np.clip(np.quantile(observed * (1 + (grid / 180) ** 2), 0.35), 0, 4))


def room_target_db(f, measured_db, tilt, bass, low_limit, *, bass_fc=150, treble_start_hz=1000, trusted=None,
                   room_gain=None):
    """从低频的宽带抬升估计房间增益，尽量避开单一共振峰。"""
    f = np.asarray(f)
    target = target_curve_db(f, tilt, bass, bass_fc=bass_fc, treble_start_hz=treble_start_hz)
    if room_gain is None:
        # Estimate the measured bass baseline before adding the requested offset.
        base = target_curve_db(f, tilt, 0, bass_fc=bass_fc, treble_start_hz=treble_start_hz)
        room_gain = estimate_room_gain(f, measured_db, base, low_limit, trusted)
    room_shelf = 1 / (1 + (f / 180) ** 2) - 1 / (1 + (1000 / 180) ** 2)
    return target + room_gain * room_shelf


def tone_adjustment_db(f, bass_db, presence_db, treble_db, f_lo, f_hi):
    """宽频带听感调整。低音提升随自然低频截止点逐步退出。"""
    f = np.asarray(f, dtype=float)
    safe_f = np.maximum(f, 1e-9)
    # 提升集中在已有输出的低频和中低频。更缓的下沿避免把
    # 保护频率抬高后只剩很窄的一段增益。
    if bass_db > 0:
        bass = bass_db / (1 + (f / 250) ** 6)
        bass *= np.clip(np.log2(safe_f / f_lo) / 0.55, 0, 1)
    else:
        bass = bass_db / (1 + (f / 180) ** 4) * np.clip(np.log2(safe_f / f_lo), 0, 1)
    presence = presence_db * np.exp(-0.5 * (np.log2(safe_f / 2300) / 0.85) ** 2)
    treble = treble_db / (1 + (6500 / safe_f) ** 4)
    low_fade = np.clip(np.log2(safe_f / f_lo), 0, 1)
    high_fade = np.clip(np.log2(f_hi / safe_f) / 0.5, 0, 1)
    return (bass + (presence + treble) * low_fade) * high_fade


def target_tone_db(f, tilt, bass, f_lo, f_hi):
    """Use the target's broad contour as tone EQ, with protected band edges."""
    safe_f = np.maximum(f, 1e-9)
    contour = target_curve_db(np.clip(safe_f, 70.0, 12000.0), tilt, bass)
    low_fade = np.clip(np.log2(safe_f / f_lo) / 0.55, 0, 1)
    high_fade = np.clip(np.log2(f_hi / safe_f) / 0.5, 0, 1)
    return np.clip(contour, -4.5, 4.5) * low_fade * high_fade


def bass_extension_hz(f, measured_db, protected_hz, trusted=None):
    """从宽带响应寻找连续有输出的低频区域，避开窄峰。"""
    grid = np.geomspace(max(20.0, protected_hz), 200, 64)
    values = np.interp(grid, f, measured_db)
    reference_grid = np.geomspace(140, 260, 32)
    reliable = np.ones_like(grid, dtype=bool)
    if trusted is not None:
        reliable = np.interp(grid, f, trusted) > 0.999
        reference_grid = reference_grid[np.interp(reference_grid, f, trusted) > 0.999]
        if len(reference_grid) < 16:
            return 200.0
    reference = np.median(np.interp(reference_grid, f, measured_db))
    present = reliable & (values >= reference - 9)
    for i in range(len(grid) - 5):
        if all(present[i:i + 6]) and present[i:].mean() >= 0.7:
            return float(grid[i])
    return 200.0


def programme_loudness_power(data, fs):
    """Gated BS.1770 power for mono or stereo music at a common analysis rate."""
    from math import gcd
    from scipy.signal import resample_poly, sosfilt

    if len(data) < 0.4 * fs:
        return None
    ratio = gcd(int(fs), 48000)
    source = data if fs == 48000 else resample_poly(data, 48000 // ratio, int(fs) // ratio, axis=0)
    k_weight = [
        [1.53512485958697, -2.69169618940638, 1.19839281085285, 1, -1.69065929318241, 0.73248077421585],
        [1, -2, 1, 1, -1.99004745483398, 0.99007225036621],
    ]
    filtered = sosfilt(k_weight, source, axis=0).reshape(len(source), -1)
    cumulative = np.r_[0.0, np.cumsum(np.einsum("ij,ij->i", filtered, filtered))]
    start = np.arange(0, len(source) - 19200 + 1, 4800)
    blocks = (cumulative[start + 19200] - cumulative[start]) / 19200
    blocks = blocks[blocks >= 10 ** ((-70 + 0.691) / 10)]
    if not len(blocks):
        return None
    return float(np.mean(blocks[blocks >= 0.1 * np.mean(blocks)]))


def delay_audio(samples, fs, delay_ms):
    """Delay a channel to the nearest sample and preserve the original buffer length."""
    shift = round(delay_ms * fs / 1000)
    if not shift:
        return samples
    result = np.zeros_like(samples)
    if shift < len(samples):
        result[shift:] = samples[:-shift]
    return result


def prepare_audition_pair(data, fs_in, fs_out, h=None, filters=(), *, include_room=False, perceptual=False,
                          room_filters=None, force_stereo=False, delay_ms=(0, 0), trim_db=(0, 0),
                          polarity=(1, 1)):
    """保留声道、补偿 FIR 延迟，并对 A/B 使用相同的峰值余量。"""
    a = np.asarray(resample_fft(data, fs_in, fs_out), dtype=float)
    if a.size == 0 or not np.all(np.isfinite(a)):
        raise ValueError("试听音频为空或包含无效采样")
    room_filters = filters if room_filters is None else room_filters
    aligned = any(delay_ms) or any(trim_db) or polarity != (1, 1)
    stereo = force_stereo or aligned or any(filt.channel != "all" for filt in (*filters, *room_filters))
    if stereo and (a.ndim == 1 or a.shape[1] == 1):
        a = np.repeat(a.reshape(-1, 1), 2, axis=1)
    if filters or room_filters:
        from .tuning import filter_audio

        b = filter_audio(a, filters, fs_out)
        room = b if room_filters == filters else filter_audio(a, room_filters, fs_out)
    else:
        b = room = a
    if h is not None:
        from .acoustics import Kernel
        b = h.process(b) if isinstance(h, Kernel) else apply_aligned_fir(b, h)
    if aligned:
        b = np.column_stack([
            delay_audio(b[:, index], fs_out, delay_ms[index]) * polarity[index] * 10 ** (trim_db[index] / 20)
            for index in range(2)
        ])
    signals = {False: a, True: b}
    if include_room and room_filters:
        signals["room"] = room
    powers = {mode: programme_loudness_power(samples, fs_out) for mode, samples in signals.items()} if perceptual else {}
    loudness_match = bool(powers) and all(power is not None for power in powers.values())
    for mode, samples in signals.items():
        rms = np.sqrt(powers[mode]) if loudness_match else np.sqrt(np.mean(samples * samples))
        if rms > 1e-12:
            target = 10 ** ((-20 + 0.691) / 20) if loudness_match else 0.12
            signals[mode] = samples * (target / rms)
    peak = max(float(np.max(np.abs(samples))) for samples in signals.values())
    # Reserve peak headroom for the real-time speaker elevation EQ in stereo audition.
    ceiling = 0.48 if force_stereo else 0.95
    common_gain = min(1.0, ceiling / peak) if peak > 0 else 1.0
    return {mode: (samples * common_gain).astype(np.float32) for mode, samples in signals.items()}


def graphic_points(
    f_corr: np.ndarray,
    corr_db: np.ndarray,
    num_points: int = 61,
    f_min: float = 20.0,
    f_max: float = 20000.0,
    round_to: float = 0.1,
):
    """在对数频率轴上取样，得到 GraphicEQ 的 (频率, 增益) 点。"""
    centers = np.geomspace(f_min, f_max, num_points)
    gains = np.interp(np.log(centers), np.log(np.maximum(f_corr, 1e-9)), corr_db)
    gains[np.isnan(gains)] = 0.0
    if round_to > 0:
        gains = np.round(gains / round_to) * round_to
    return centers, gains


def graphic_eq_text(centers: np.ndarray, gains: np.ndarray) -> str:
    """生成 Equalizer APO 的 GraphicEQ 一行文本。"""
    parts = [f"{fc:g} {g:g}" for fc, g in zip(centers, gains)]
    return "GraphicEQ: " + "; ".join(parts)


def parse_graphic_eq(text):
    try:
        fields = text.split(":", 1)[1].split(";")
        points = np.asarray([list(map(float, item.split())) for item in fields if item.strip()])
    except (IndexError, ValueError):
        return None
    if points.ndim != 2 or points.shape[1] != 2 or len(points) < 2 or not np.all(np.isfinite(points)):
        return None
    f, gains = points.T
    if np.any(f <= 0) or np.any(np.diff(f) <= 0):
        return None
    return f, gains


def describe_verification(expected, observed, *, shared_reference=False):
    """比较 EQ 变化。旧测量没有共同电平参考时，只比较谱形。"""
    expected, observed = np.asarray(expected), np.asarray(observed)
    if not shared_reference:
        expected = expected - np.median(expected)
        reference = np.abs(expected) < 0.5
        offset = np.median(observed[reference] - expected[reference]) if reference.any() else np.median(observed)
        observed = observed - offset
    affected = np.abs(expected) >= 1
    if not affected.any():
        return "当前配置的预期变化不足 1 dB，可能难以靠复测确认。可以用较明显的音色预设做 A/B 对比。"
    model = expected[affected]
    actual = observed[affected]
    error = float(np.sqrt(np.mean((actual - model) ** 2)))
    unchanged = float(np.sqrt(np.mean(actual ** 2)))
    if error < 0.75 * unchanged and error <= 2:
        verdict = "实测变化与当前 EQ 的预期相符。"
    elif unchanged < 0.45 * float(np.sqrt(np.mean(model ** 2))):
        verdict = "实测变化明显小于预期。请检查所选输出是否挂载 Equalizer APO，并确认复测前的音量设置。"
    else:
        verdict = "实测变化与预期不吻合。请检查麦克风位置、音量与输出设备，再重复验证。"
    return f"{verdict}\n主要调整频段内，预期与实测的误差为 {error:.1f} dB RMS。"


def preamp_db(gains: np.ndarray) -> float:
    """根据最大提升量给出负前置增益，避免数字削波。"""
    return -max(0.0, float(np.max(gains)))


def fir_from_response(
    freqs: np.ndarray,
    gain_db: np.ndarray,
    fs: float,
    ntaps: int = 4096,
) -> np.ndarray:
    """频率采样法设计线性相位 FIR，逼近任意幅度曲线。"""
    freqs = np.asarray(freqs, dtype=np.float64)
    gain_db = np.asarray(gain_db, dtype=np.float64)
    grid = np.fft.rfftfreq(ntaps)
    f_norm = np.maximum(freqs, 1e-9) / fs
    g_db = np.interp(grid, f_norm, gain_db)
    g = 10.0 ** (g_db / 20.0)
    delay = (ntaps - 1) / 2
    h_spec = g * np.exp(-1j * 2 * np.pi * grid * delay)
    h = np.fft.irfft(h_spec, ntaps)
    h *= np.hamming(ntaps)
    return h


def apply_fir(x: np.ndarray, h: np.ndarray) -> np.ndarray:
    """对信号做 FIR 滤波（保持长度不变）。

    短信号直接卷积；长音频（整首歌）改用 FFT 重叠相加，
    避免 O(n·m) 的直算在几分钟的音频上卡住。
    """
    x = np.asarray(x, dtype=np.float64)
    h = np.asarray(h, dtype=np.float64)
    if x.ndim == 2:
        return np.column_stack([apply_fir(x[:, channel], h) for channel in range(x.shape[1])])
    n, m = len(x), len(h)
    if n == 0 or m == 0:
        return x.copy()
    if n * m <= 4_000_000:
        return np.convolve(x, h, mode="full")[:n]
    block = max(65536, next_pow2(4 * m))
    nfft = next_pow2(block + m - 1)
    h_spec = np.fft.rfft(h, nfft)
    out = np.zeros(n + m - 1, dtype=np.float64)
    for start in range(0, n, block):
        seg = x[start : start + block]
        conv = np.fft.irfft(np.fft.rfft(seg, nfft) * h_spec, nfft)
        end = min(start + nfft, out.shape[0])
        out[start:end] += conv[: end - start]
    return out[:n]


def graphic_eq_fir(centers, gains, fs):
    taps = 8193
    grid = np.fft.rfftfreq(taps, 1 / fs)
    tone = np.interp(np.log(np.maximum(grid, 1e-9)), np.log(centers), gains)
    return fir_from_response(grid, tone, fs=fs, ntaps=taps)


def apply_aligned_fir(samples, kernel):
    delay = (len(kernel) - 1) // 2
    padding = ((0, delay + 1),) + ((0, 0),) * (samples.ndim - 1)
    return apply_fir(np.pad(samples, padding), kernel)[delay:delay + len(samples)]


def test_signal(kind: str, fs: float, duration: float = 10.0, freq: float = 1000.0, seed: int = 12345):
    """生成试听用的基础测试信号。

    kind: "white"（白噪声）/ "pink"（粉红噪声）/ "sweep"（对数扫频）/ "sine"（正弦）
    """
    n = int(round(duration * fs))
    if n <= 0:
        raise ValueError("测试信号时长无效")
    rng = np.random.default_rng(seed)
    t = np.arange(n) / fs
    if kind == "white":
        x = rng.standard_normal(n)
    elif kind == "pink":
        white = rng.standard_normal(n)
        spec = np.fft.rfft(white)
        f = np.fft.rfftfreq(n, 1.0 / fs)
        spec = spec / np.sqrt(np.maximum(f, 1.0))
        spec[0] = 0.0
        x = np.fft.irfft(spec, n)
    elif kind == "sweep":
        return exponential_sweep(fs, 20.0, min(20000.0, fs * 0.45), duration, amplitude=0.5)
    elif kind == "sine":
        x = np.sin(2 * np.pi * float(freq) * t)
    else:
        raise ValueError(f"未知测试信号: {kind}")
    peak = np.max(np.abs(x))
    if peak > 0:
        x = x / peak * 0.5
    fade = int(0.02 * fs)
    if fade > 0 and 2 * fade < n:
        x[:fade] *= np.linspace(0.0, 1.0, fade)
        x[-fade:] *= np.linspace(1.0, 0.0, fade)
    return x.astype(np.float32)


def resample_fft(x: np.ndarray, fs_in: float, fs_out: float) -> np.ndarray:
    """基于频谱截断/补零的带限重采样，正确处理奇偶长度与奈奎斯特频点。"""
    if np.asarray(x).ndim == 2:
        return np.column_stack([resample_fft(np.asarray(x)[:, channel], fs_in, fs_out) for channel in range(np.asarray(x).shape[1])])
    if int(round(fs_in)) == int(round(fs_out)):
        return np.asarray(x, dtype=np.float32)
    x = np.asarray(x, dtype=np.float64)
    n = len(x)
    if n == 0:
        return np.asarray(x, dtype=np.float32)
    n_out = max(1, int(round(n * float(fs_out) / float(fs_in))))
    spec = np.fft.rfft(x)
    new_spec = np.zeros(n_out // 2 + 1, dtype=complex)
    common = min(n, n_out)
    new_spec[:common // 2 + 1] = spec[:common // 2 + 1]
    if common % 2 == 0:
        if n_out < n:
            new_spec[common // 2] *= 2
        elif n_out > n:
            new_spec[common // 2] *= 0.5
    y = np.fft.irfft(new_spec, n_out)
    y *= n_out / n
    return y.astype(np.float32)
