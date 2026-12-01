"""Fit room EQ supported by multiple listening positions."""

from dataclasses import dataclass
import re

import numpy as np

from . import dsp

MIN_BAND_SNR = 14.0


def trusted_bins(f, snr, low, high):
    if snr is None:
        return np.ones_like(f, dtype=bool)
    centers, values = snr
    # Outside a captured sweep, adjacent octave windows include less signal.
    band = (centers >= low) & (centers <= high)
    if not band.any():
        return np.zeros_like(f, dtype=bool)
    log_f = np.log2(np.maximum(f, 1e-9))
    return np.interp(log_f, np.log2(centers[band]), values[band]) >= MIN_BAND_SNR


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


def required_preamp(centers, gains, filters, fs):
    """Estimate headroom from the complete exported EQ and round down to 0.1 dB."""
    if not filters:
        return dsp.preamp_db(gains)
    anchors = np.r_[centers, [p.frequency for p in filters]]
    grid = np.unique(np.r_[np.geomspace(1, fs / 2, 8192), anchors[anchors < fs / 2]])
    total = np.interp(np.log(grid), np.log(centers), gains) + combined_response(grid, filters, fs)
    peak = float(np.max(total))
    return -np.ceil(peak * 10) / 10 if peak > 1e-7 else 0.0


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


def fit_room_filters(f, positions, target, low, high, max_cut=5.0, max_filters=5, fs=48000, trusted=None):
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
    usable = np.ones_like(grid, dtype=bool) if trusted is None else np.interp(grid, f, trusted) > 0.999
    if not usable.any():
        return []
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
        if not usable[np.abs(np.log2(grid / peak)) <= 0.33].all():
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
        scores = np.mean((positive ** 2 + 2.5 * loss ** 2)[:, usable], axis=1)
        return float((scores.sum() + scores[0]) / (len(scores) + 1))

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


def room_boost_limit(calibrated):
    return 2.0 if calibrated else 1.5


def fit_auto_room_filters(f, positions, target, low, high, max_cut, fs, calibrated, channel_checks=(), *,
                          max_boost=None, max_filters=5, trusted=None):
    """Allow one small, broad boost when every relevant response supports it."""
    cuts = fit_room_filters(f, positions, target, low, high, max_cut=max_cut, max_filters=max_filters, fs=fs,
                            trusted=trusted)
    limit = room_boost_limit(calibrated)
    if max_boost is not None:
        limit = min(limit, max_boost)
    # Require useful output below the candidate and measured recovery on both shoulders.
    start = max(80, low * 2 ** 0.62)
    stop = min(240, high / 2 ** 0.62, fs * 0.45 / 2 ** 0.62)
    if limit <= 0 or len(positions) < 3 or len(cuts) >= max_filters or start >= stop:
        return cuts

    grid = np.geomspace(low, min(high, fs * 0.45), 360)
    measured = np.stack([np.interp(grid, f, db) for db in (*positions, *channel_checks)])
    errors = measured - np.interp(grid, f, target)
    baseline = errors + combined_response(grid, cuts, fs)
    best, best_score = None, 0.025
    for frequency in np.geomspace(start, stop, 30):
        offset = np.log2(grid / frequency)
        if trusted is not None and np.any(np.interp(grid[np.abs(offset) <= 0.6], f, trusted) < 0.999):
            continue
        core = np.abs(offset) <= 0.36
        shoulders = np.stack([errors[:, np.abs(offset - side) <= 0.05].mean(axis=1)
                              for side in (-0.55, 0.55)])
        band = errors[:, core]
        median = np.median(band, axis=1)
        # Require a broad deficit in all positions and available channels. Reject
        # sharp/deep cancellation, seat disagreement, and weak speaker extension.
        if (band.max() > -1.1 or median.max() > -1.8 or band.min() < -7 or measured[:, core].min() < -8
                or np.max(np.ptp(band, axis=0)) > 2.5
                or np.any(shoulders.min(axis=0) - median < 0.8)):
            continue
        gain = min(limit, -float(median.max()) - 0.6)
        for fraction in (0.6, 1.0):
            filt = PeakFilter(round(float(frequency), 1), round(gain * fraction, 1), 1.05)
            if not 0 < filt.gain <= limit:
                continue
            residual = baseline + filt.response(grid, fs)
            before = np.maximum(-baseline[:, core] - 0.6, 0)
            after = np.maximum(-residual[:, core] - 0.6, 0)
            overshoot = np.maximum(residual - np.maximum(baseline, 0) - 0.5, 0)
            # Reward consistent improvement and avoid making adjacent peaks louder.
            score = float(np.min(np.mean(before ** 2 - after ** 2, axis=1)) * np.mean(core)
                          - 4 * np.max(np.mean(overshoot ** 2, axis=1)) - 0.035 * filt.gain)
            if score > best_score:
                best, best_score = filt, score
    return sorted([*cuts, best], key=lambda filt: filt.frequency) if best else cuts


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
    max_boost: float
    bass_fc: int
    treble_start_hz: int
    max_filters: int
    smooth_fraction: int = 6
    graphic_points: int = 61


def protected_bass_band(f, supported, target, low, high):
    """Sample the working bass below 200 Hz, excluding shared peaks."""
    start, stop = max(low, f[0]), min(high, f[-1], 200)
    if stop <= start:
        return np.array([]), np.array([], dtype=bool)
    grid = np.geomspace(start, stop, 160)
    return grid, np.interp(grid, f, supported - target) < 1.5


def plan_auto_tune(f, responses, measured_low, measured_high, fs, calibrated=False, channel_checks=(), trusted=None):
    """Derive a descending target and conservative adjustments from measured responses."""
    _, supported, upper = dsp.spatial_room_response(responses)
    high = int(min(measured_high, fs * 0.45, f[-1]))
    floor = min(200, max(35, measured_low))
    extension = floor
    if measured_low <= 140 and high >= 260:
        extension = dsp.bass_extension_hz(f, supported, floor, trusted)
    low = int(np.ceil(extension))

    def band_values(values, start, stop):
        start, stop = max(start, measured_low), min(stop, high)
        if start >= stop:
            return np.array([])
        band = np.geomspace(start, stop, 64)
        if trusted is not None:
            reliable = np.interp(band, f, trusted) > 0.999
            if reliable.mean() < 0.75:
                return np.array([])
            band = band[reliable]
        return np.interp(band, f, values)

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
        middle = band_values(supported, 800, 1600)
        top = band_values(supported, 3800, 7500)
        if len(middle) and len(top):
            slope = (np.median(top) - np.median(middle)) / np.log2(5300 / 1130)
            tilt = round(float(np.clip(slope, -1.2, -0.6)), 1)
    bass_fc = int(np.clip(10 * round(1.4 * search_low / 10), 150, 220))
    treble_start = 1000
    base = dsp.target_curve_db(f, tilt, 0, bass_fc=bass_fc, treble_start_hz=treble_start)
    bass_weight = dsp.target_curve_db(f, tilt, 1, bass_fc=bass_fc, treble_start_hz=treble_start) - base
    usable_bass = band_values((supported - base) / np.maximum(bass_weight, 0.1),
                              max(65, search_low * 1.12), 175)
    bass = round(float(np.clip(np.quantile(usable_bass, 0.35), 0, 6)), 1) if len(usable_bass) else 0.0
    target = dsp.room_target_db(f, supported, tilt, bass, search_low, bass_fc=bass_fc,
                                treble_start_hz=treble_start, trusted=trusted)

    excess = band_values(supported - target, search_low, search_high)
    max_cut = round(float(np.clip(np.quantile(excess, 0.93) * 0.85, 2.5, 5.5)), 1) if len(excess) else 2.5
    filters = fit_auto_room_filters(f, responses, target, search_low, search_high, max_cut,
                                    fs, calibrated, channel_checks, trusted=trusted)
    boost = next((p for p in filters if p.gain > 0), None)
    strength = 0
    if filters:
        grid = np.geomspace(search_low, search_high, 360)
        errors = np.stack([np.interp(grid, f, response - target) for response in responses])
        bass_grid, normal_bass = protected_bass_band(f, supported, target, search_low, search_high)
        usable = np.ones_like(grid, dtype=bool)
        if trusted is not None:
            usable = np.interp(grid, f, trusted) > 0.999
            normal_bass &= np.interp(bass_grid, f, trusted) > 0.999
        boost_band = np.abs(np.log2(grid / boost.frequency)) <= 0.36 if boost else np.zeros_like(grid, dtype=bool)

        def cost(percent):
            scaled = [PeakFilter(p.frequency, round(p.gain * percent / 100, 1), p.q) for p in filters]
            gain = combined_response(grid, scaled, fs)
            if normal_bass.any() and np.mean(combined_response(bass_grid[normal_bass], scaled, fs)) < -0.75:
                return float("inf")
            residual = errors + gain
            excess = np.maximum(residual - 0.6, 0)
            loss = np.maximum(np.minimum(errors, 0) - residual - 0.35, 0)
            shortfall = np.maximum(-residual - 0.6, 0) * boost_band
            scores = np.mean((excess ** 2 + 4 * loss ** 2 + shortfall ** 2)[:, usable], axis=1)
            return float((scores.sum() + scores[0]) / (len(scores) + 1) + 0.18 * np.mean(np.abs(gain)))

        strength = min((0, 45, 60, 75, 90, 100), key=cost)

    treble = 0.0
    if measured_low <= 1600 and high >= 11000:
        excess = band_values(supported - dsp.target_curve_db(f, tilt, bass, bass_fc=bass_fc,
                             treble_start_hz=treble_start), 6000, 10500)
        threshold = 1.5 if calibrated else 3.3
        if len(excess):
            treble = round(float(np.clip((threshold - np.quantile(excess, 0.25)) * 0.65,
                                        -2.8 if calibrated else -1.4, 0)), 1)
            if abs(treble) < 0.5:
                treble = 0.0
    return AutoTunePlan(low, control_high, tilt, bass, max_cut, strength, treble, high,
                        room_boost_limit(calibrated) if boost else 0, bass_fc, treble_start,
                        len(filters))
