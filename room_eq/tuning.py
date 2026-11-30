"""Fit a small set of peak cuts supported by multiple listening positions."""

from dataclasses import dataclass
import re

import numpy as np

from . import dsp


@dataclass(frozen=True)
class PeakFilter:
    frequency: float
    gain: float
    q: float

    def coefficients(self, fs):
        # RBJ peaking EQ, https://www.w3.org/TR/audio-eq-cookbook/
        w = 2 * np.pi * self.frequency / fs
        amplitude = 10 ** (self.gain / 40)
        alpha = np.sin(w) / (2 * self.q)
        middle = -2 * np.cos(w)
        a0 = 1 + alpha / amplitude
        return np.array([1 + alpha * amplitude, middle, 1 - alpha * amplitude,
                         a0, middle, 1 - alpha / amplitude]) / a0

    def response(self, f, fs):
        b0, b1, b2, _, a1, a2 = self.coefficients(fs)
        z = np.exp(-2j * np.pi * np.asarray(f) / fs)
        transfer = (b0 + (b1 + b2 * z) * z) / (1 + (a1 + a2 * z) * z)
        return 20 * np.log10(np.abs(transfer))

    def apo_line(self):
        return f"Filter: ON PK Fc {self.frequency:.1f} Hz Gain {self.gain:.1f} dB Q {self.q:.2f}"


def combined_response(f, filters, fs):
    db = np.zeros_like(f, dtype=float)
    for filt in filters:
        if filt.frequency < fs / 2:
            db += filt.response(f, fs)
    return db


def filter_audio(data, filters, fs):
    """Run the same peaking sections used by APO on each audition channel."""
    from scipy.signal import sosfilt

    sections = [filt.coefficients(fs) for filt in filters if filt.frequency < fs / 2]
    return sosfilt(np.asarray(sections), data, axis=0) if sections else data


def parse_filters(text):
    bands = []
    number = r"([+-]?(?:\d+(?:\.\d*)?|\.\d+))"
    pattern = rf"Filter:\s+ON\s+PK\s+Fc\s+{number}\s+Hz\s+Gain\s+{number}\s+dB\s+Q\s+{number}"
    for line in text.splitlines():
        match = re.fullmatch(pattern, line, re.IGNORECASE)
        if match:
            frequency, gain, q = map(float, match.groups())
            if 0 < frequency <= 20000 and abs(gain) <= 24 and 0.1 <= q <= 30:
                bands.append(PeakFilter(frequency, gain, q))
    return bands


def fit_room_filters(f, positions, target, low, high, max_cut=5.0, max_filters=5, fs=48000):
    """Fit shared prominent peaks on a log-frequency grid.

    Require at least three points. The lower quartile limits cuts to peaks
    supported across positions. The score penalizes pushing any position
    below its original level where it is already close to or below target.
    """
    if len(positions) < 3 or high <= low or max_cut < 0.5:
        return []
    high = min(high, fs * 0.45)
    if high <= low:
        return []
    grid = np.geomspace(low, high, 360)
    target_grid = np.interp(grid, f, target)
    errors = np.stack([np.interp(grid, f, position) - target_grid for position in positions])
    common = np.percentile(errors, 25, axis=0)
    # Remove very narrow fluctuations from the peak test while retaining low-frequency modes.
    half = max(2, round(0.045 / (np.log2(grid[1]) - np.log2(grid[0]))))
    smoothed = np.convolve(np.pad(common, half, mode="edge"), np.ones(2 * half + 1) / (2 * half + 1), "valid")
    peaks = np.flatnonzero((smoothed[1:-1] >= smoothed[:-2]) &
                           (smoothed[1:-1] > smoothed[2:]) &
                           (smoothed[1:-1] >= 2.5)) + 1
    candidates = []
    for index in peaks:
        peak = grid[index]
        if peak < low * 1.10 or peak > high / 1.10:
            continue
        shoulder = np.interp(peak * np.array([2 ** -0.33, 2 ** 0.33]), grid, smoothed)
        if smoothed[index] - np.max(shoulder) < 1.3:
            continue
        cut = min(max_cut, smoothed[index] * 0.8)
        for q in (1.4, 2.2, 3.5, 5.5, 8.0):
            if peak > 200 and q > 5.5:
                continue
            for scale in (0.6, 1.0):
                filt = PeakFilter(round(peak, 1), -round(cut * scale, 1), q)
                candidates.append((filt, filt.response(grid, fs)))

    def cost(residual):
        positive = np.maximum(residual - 0.6, 0)
        loss = np.maximum(np.minimum(errors, 0) - residual - 0.5, 0)
        return float(np.mean(positive ** 2 + 2.5 * loss ** 2))

    total = np.zeros_like(grid)
    selected = []
    for _ in range(max_filters):
        before = cost(errors + total)
        best_score, best = 0.0, None
        for filt, shape in candidates:
            if any(abs(np.log2(filt.frequency / used.frequency)) < 0.15 for used in selected):
                continue
            candidate = total + shape
            if candidate.min() < -min(8.0, max_cut + 1.0):
                continue
            score = before - cost(errors + candidate)
            if score > best_score:
                best_score, best = score, (filt, shape)
        if best is None or best_score < 0.015:
            break
        filt, shape = best
        selected.append(filt)
        total += shape
    return sorted(selected, key=lambda filt: filt.frequency)


def strongest_dip(f, response, low, high):
    """Find a local depression below both shoulders, away from band edges."""
    if high <= low * 1.5:
        return None
    grid = np.geomspace(low * 1.25, high / 1.25, 180)
    center = np.interp(grid, f, response)
    left = np.interp(grid / 1.25, f, response)
    right = np.interp(grid * 1.25, f, response)
    depth = np.minimum(left, right) - center
    index = int(np.argmax(depth))
    return (float(grid[index]), float(depth[index])) if depth[index] >= 6 else None


@dataclass(frozen=True)
class AutoTunePlan:
    low_hz: int
    high_hz: int
    tilt: float
    bass: float
    max_cut: float
    room_strength: int
    treble: float
    tone_high_hz: float


def plan_auto_tune(f, responses, measured_low, measured_high, fs, calibrated=False):
    """Derive a descending target and conservative cuts from normalized responses."""
    _, supported, upper = dsp.spatial_room_response(responses)
    high = int(min(measured_high, fs * 0.45, f[-1]))
    floor = min(200, max(35, measured_low))
    extension = dsp.bass_extension_hz(f, supported, floor) if measured_low <= 140 and high >= 260 else floor
    low = int(np.ceil(extension))

    def band_values(values, start, stop):
        start, stop = max(start, measured_low), min(stop, high)
        if start >= stop:
            return np.array([])
        return np.interp(np.geomspace(start, stop, 64), f, values)

    spread = band_values(upper - supported, 160, 460)
    variability = np.median(spread) if len(spread) else 0
    search_high = round(np.clip(390 - 32 * variability, 240, 390) / 10) * 10
    # The manual control needs room for at least one octave. The actual
    # search and the UI both respect the recorded/calibrated band.
    control_high = max(100, 2 * low, min(search_high, high))
    search_low = max(low, measured_low)
    search_high = min(control_high, high)

    tilt = -0.7
    if measured_low <= 800 and high >= 7500:
        middle = np.median(band_values(supported, 800, 1600))
        top = np.median(band_values(supported, 3800, 7500))
        tilt = round(float(np.clip((top - middle) / np.log2(5300 / 1130), -1.2, -0.6)), 1)
    base = dsp.target_curve_db(f, tilt, 0)
    bass_weight = dsp.target_curve_db(f, tilt, 1) - base
    usable_bass = band_values((supported - base) / np.maximum(bass_weight, 0.1),
                              max(65, search_low * 1.12), 175)
    bass = round(float(np.clip(np.quantile(usable_bass, 0.35), 0, 6)), 1) if len(usable_bass) else 0.0
    target = dsp.room_target_db(f, supported, tilt, bass, search_low)

    excess = band_values(supported - target, search_low, search_high)
    max_cut = round(float(np.clip(np.quantile(excess, 0.93) * 0.85, 2.5, 5.5)), 1) if len(excess) else 2.5
    filters = fit_room_filters(f, responses, target, search_low, search_high, max_cut=max_cut, fs=fs)
    strength = 0
    if filters:
        grid = np.geomspace(search_low, search_high, 360)
        errors = np.stack([np.interp(grid, f, response - target) for response in responses])

        def cost(percent):
            scaled = [PeakFilter(p.frequency, round(p.gain * percent / 100, 1), p.q) for p in filters]
            gain = combined_response(grid, scaled, fs)
            residual = errors + gain
            excess = np.maximum(residual - 0.6, 0)
            loss = np.maximum(np.minimum(errors, 0) - residual - 0.35, 0)
            return float(np.mean(excess ** 2 + 4 * loss ** 2) + 0.18 * np.mean(np.abs(gain)))

        strength = min((0, 45, 60, 75, 90, 100), key=cost)

    treble = 0.0
    if measured_low <= 1600 and high >= 11000:
        excess = band_values(supported - dsp.target_curve_db(f, tilt, bass), 6000, 10500)
        threshold = 1.5 if calibrated else 3.3
        treble = round(float(np.clip((threshold - np.quantile(excess, 0.25)) * 0.65,
                                    -2.8 if calibrated else -1.4, 0)), 1)
    return AutoTunePlan(low, control_high, tilt, bass, max_cut, strength, treble, high)
