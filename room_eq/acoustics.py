"""Speaker/room experiments. No device access, file writes or system configuration."""
from dataclasses import dataclass

import numpy as np
from scipy.ndimage import gaussian_filter1d
from scipy.signal import hilbert

from . import dsp, tuning


@dataclass(frozen=True)
class Kernel:
    samples: np.ndarray
    latency: int

    def process(self, audio):
        if audio.ndim != 2 or audio.shape[1] != 2:
            raise ValueError("双声道卷积需要立体声输出。")
        padded = np.pad(audio, ((0, self.latency), (0, 0)))
        return np.column_stack([dsp.apply_fir(padded[:, i], h)[self.latency:] for i, h in enumerate(self.samples.T)])


def design(eq, fs, mode):
    """Render only the EQ bank. Alignment is applied separately, exactly once."""
    if mode not in ("minimum", "mixed", "linear") or not 16000 <= fs <= 192000:
        raise ValueError("不支持的相位模式或采样率。")
    bank = eq["audition_filters"]
    if any(p.frequency >= fs / 2 for p in bank):
        raise ValueError("部分滤波器超出采样率支持范围，请提高采样率。")
    n = 2 ** int(np.ceil(np.log2(fs * .32)))
    bins = np.fft.rfftfreq(2 * n, 1 / fs)
    graphic = np.interp(np.log(np.maximum(bins, 1)), np.log(eq["centers"]), eq["gains"])
    latency = {"minimum": 0, "mixed": n // 4, "linear": n // 2}[mode]
    channels = []
    for side in ("L", "R"):
        db = graphic + tuning.combined_response(bins, bank, fs, side)
        if not np.isfinite(db).all() or np.max(abs(db)) > 120:
            raise ValueError("增益超出 FIR 设计范围。")
        log_gain = db * (np.log(10) / 20)
        # Fold the real cepstrum to the causal half, preserving DC and Nyquist.
        cep = np.fft.irfft(log_gain)
        cep[1:n] *= 2
        cep[n + 1:] = 0
        phase = np.fft.rfft(cep).imag
        if mode == "linear":
            phase[:] = 0
        elif mode == "mixed":
            # Keep bass near minimum phase, transition smoothly to linear phase.
            phase *= 1 / (1 + (bins / 500) ** 4)
        h = np.roll(np.fft.irfft(np.exp(log_gain + 1j * phase)), latency)[:n + 1]
        fade = n // 8
        window = np.hanning(fade * 2)
        h[-fade:] *= window[fade:]
        if latency:
            h[:fade] *= window[:fade]
        channels.append(h)
    return Kernel(np.column_stack(channels), latency)


def export_kernel(kernel, fs, eq):
    """Bake in alignment, polarity and headroom for independent stereo convolvers."""
    delay = np.asarray(eq["delay_ms"]) * fs / 1000
    guard = 32 if np.any(delay % 1) else 0
    data = np.zeros((len(kernel.samples) + int(max(delay)) + 2 * guard, 2))
    for i, samples in enumerate(kernel.samples.T):
        start = int(delay[i])
        if guard:
            frac = np.sinc(np.arange(-guard, guard + 1) - (delay[i] % 1)) * np.kaiser(2 * guard + 1, 9)
            samples = np.convolve(samples, frac / frac.sum())
        data[start:start + len(samples), i] = samples * eq["polarity"][i] * 10 ** (eq["trim_db"][i] / 20)
    peak = np.max(abs(np.fft.rfft(data, n=dsp.next_pow2(4 * len(data)), axis=0)))
    gain = min(float(eq["preamp"]), -20 * np.log10(max(peak, 1)))
    return Kernel((data * 10 ** (gain / 20)).astype(np.float32), kernel.latency + guard), gain


def impulse_metrics(samples, fs):
    """Relative to the impulse peak; never infer inter-speaker delay from cropped IRs."""
    x = np.asarray(samples, float)
    if x.ndim != 1 or x.size < 64 or not np.isfinite(x).all() or not np.max(abs(x)):
        raise ValueError("没有可用的脉冲响应。")
    origin = int(np.argmax(abs(x)))
    t = (np.arange(len(x)) - origin) / fs
    envelope = abs(hilbert(x))
    etc = 20 * np.log10(np.maximum(envelope / envelope.max(), 1e-6))
    energy = x[origin:] ** 2
    decay = np.cumsum(energy[::-1])[::-1]
    decay = 10 * np.log10(np.maximum(decay / decay[0], 1e-12))
    times = np.arange(decay.size) / fs
    estimates = []
    for start, end in ((0, -10), (-5, -25)):
        use = (decay <= start) & (decay >= end)
        estimate = None
        if use.sum() >= .01 * fs and times[use][-1] < times[-1] * .75:
            slope, intercept = np.polyfit(times[use], decay[use], 1)
            residual = decay[use] - slope * times[use] - intercept
            if (slope < 0 and np.var(residual) < .05 * np.var(decay[use])
                    and decay[int(.9 * len(decay))] < end - 10):
                estimate = -60 / slope
        estimates.append(estimate)
    n = dsp.next_pow2(len(x))
    freq = np.fft.rfftfreq(n, 1 / fs)
    spectrum = np.fft.rfft(x, n) * np.exp(2j * np.pi * freq * origin / fs)
    phase = np.angle(spectrum)
    # Local slope using a power-weighted spectral derivative. Hide near-zero bins.
    power = abs(spectrum) ** 2
    sigma = max(.5, 3 * n / fs)
    denom = gaussian_filter1d(power, sigma)
    derivative = np.fft.rfft(x * t, n) * np.exp(2j * np.pi * freq * origin / fs)
    group = gaussian_filter1d((derivative * spectrum.conj()).real, sigma) / np.maximum(denom, 1e-30)
    weak = power < np.max(power) * 1e-6
    phase[weak] = np.nan
    group[weak] = np.nan
    return dict(etc=(1000 * t, etc), decay=(times * 1000, decay),
                phase=(freq, np.rad2deg(phase)), group=(freq, group * 1000), estimates=estimates)


def placement(dimensions, speakers, seat, height, ear):
    """Rectangular room, front wall y=0. Axial modes and first mirror paths only."""
    dims = np.asarray(dimensions, float)
    sources = np.column_stack([np.asarray(speakers, float), [height] * 2])
    listener = np.r_[seat, ear]
    points = np.vstack([sources, listener])
    if not np.isfinite(points).all() or np.any(points <= 0) or np.any(points >= dims):
        raise ValueError("请将音箱和听位放在房间内部。")
    direct = np.linalg.norm(sources - listener, axis=1)
    if min(direct) < .2:
        raise ValueError("听位离音箱太近。")
    modes = []
    for axis, length in enumerate(dims):
        for order in range(1, int(300 * 2 * length / 343) + 1):
            k = np.pi * order / length
            coupling = np.mean(abs(np.cos(k * sources[:, axis]))) * abs(np.cos(k * listener[axis]))
            modes.append((343 * order / (2 * length), float(coupling), axis, order))
    paths = []
    for axis, length in enumerate(dims):
        for wall in (0, length):
            mirrored = sources.copy()
            mirrored[:, axis] = 2 * wall - mirrored[:, axis]
            delta = np.linalg.norm(mirrored - listener, axis=1) - direct
            paths.append(343 / (2 * np.maximum(delta, .001)))
    return direct, sorted(modes), np.asarray(paths)


def suggest_seat(dimensions, speakers, seat, height, ear, peaks=()):
    """Compare nearby listening positions for measured bass peaks, keeping stereo balance."""
    best = None
    for offset in np.arange(-4, 5) * .1:
        pos = (seat[0], seat[1] + offset)
        if pos[1] < max(p[1] for p in speakers) + .25 or pos[1] > dimensions[1] - .25:
            continue
        distances, modes, _ = placement(dimensions, speakers, pos, height, ear)
        loss = 0.
        for f, coupling, _, _ in modes:
            if 30 <= f <= 200:
                weight = 1 + 3 * any(abs(np.log2(f / peak)) < .1 for peak in peaks)
                loss += weight * coupling ** 2
        loss += 2 * abs(distances[0] - distances[1]) + .3 * abs(offset)
        if best is None or loss < best[0]:
            best = loss, float(offset)
    return None if best is None else best[1]
