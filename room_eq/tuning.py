"""Fit room EQ supported by multiple listening positions."""

from dataclasses import dataclass, replace
import re

import numpy as np

from . import dsp

MIN_BAND_SNR = 14.0


def usable_sweep_bands(snr, low, high):
    if snr is None:
        return 0
    centers, values = snr
    return np.count_nonzero((centers >= low) & (centers <= high) & (values >= MIN_BAND_SNR))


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
    channel: str = "all"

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


def combined_response(f, filters, fs, channel="all"):
    db = np.zeros_like(f, dtype=float)
    for filt in filters:
        if filt.frequency < fs / 2 and filt.channel in ("all", channel):
            db += filt.response(f, fs)
    return db


def required_preamp(centers, gains, filters, fs):
    """Estimate headroom from the complete exported EQ and round down to 0.1 dB."""
    if not filters:
        return dsp.preamp_db(gains)
    anchors = np.r_[centers, [p.frequency for p in filters]]
    grid = np.unique(np.r_[np.geomspace(1, fs / 2, 8192), anchors[anchors < fs / 2]])
    tone = np.interp(np.log(grid), np.log(centers), gains)
    peak = max(float(np.max(tone + combined_response(grid, filters, fs, channel))) for channel in ("L", "R"))
    return -np.ceil(peak * 10) / 10 if peak > 1e-7 else 0.0


def stereo_balance_db(position):
    """Move a stereo image by attenuating the opposite speaker, up to 12 dB."""
    return -0.12 * max(position, 0), -0.12 * max(-position, 0)


def elevation_filters(position):
    """Approximate relative height cues with broad, limited peaking filters."""
    # Gardner & Martin, MIT Media Lab, 1994, KEMAR diffuse-field responses.
    # Approximate the smoothed ±40°/0° spectra averaged over 15–35° azimuth and both ears.
    above = ((7100, 3.0, 1.8), (10500, -5.0, 2.3), (13700, -1.8, 1.8))
    below = ((6200, -4.4, 2.8), (8100, 2.5, 3.0), (10800, -4.8, 2.0))
    strength = abs(position) / 100
    profile = above if position > 0 else below
    return tuple(PeakFilter(fc, gain, q) for fc, db, q in profile if (gain := round(strength * db, 1)))


def balance_apo_line(balance):
    left, right = (10 ** (db / 20) for db in balance)
    return f"Copy: L={left:.8f}*L R={right:.8f}*R"


def parse_balance_db(text):
    match = re.search(r"^Copy: L=(\d+\.\d+)\*L R=(\d+\.\d+)\*R$", text, re.MULTILINE)
    if match:
        gains = tuple(map(float, match.groups()))
        if all(0 < gain <= 1 for gain in gains):
            return tuple(round(20 * np.log10(gain), 2) for gain in gains)
    return 0.0, 0.0


def filter_audio(data, filters, fs, *, channel="all"):
    """Run the same peaking sections used by APO on each audition channel."""
    from scipy.signal import sosfilt

    def apply(samples, channel):
        sections = [filt.coefficients(fs) for filt in filters
                    if filt.frequency < fs / 2 and filt.channel in ("all", channel)]
        return sosfilt(sections, samples, axis=0) if sections else samples

    if data.ndim == 2 and data.shape[1] == 2 and any(filt.channel != "all" for filt in filters):
        return np.column_stack([apply(data[:, i], channel) for i, channel in enumerate(("L", "R"))])
    return apply(data, channel)


def predict_impulse(impulse, eq, fs, channel):
    """Use the audition chain to predict a single channel without global preamp gain."""
    result = filter_audio(impulse, eq["filters"], fs, channel=channel)
    if np.any(eq["gains"]):
        fir = dsp.graphic_eq_fir(eq["centers"], eq["gains"], fs)
        result = dsp.apply_aligned_fir(result, fir)
    balance = eq["balance_db"]
    return result * 10 ** (balance[int(channel == "R")] / 20) if channel != "all" else result


def apo_filter_lines(filters, graphic=None):
    scoped = any(filt.channel != "all" for filt in filters)
    lines = ["Channel: all"] if scoped else []
    lines.extend(filt.apo_line() for filt in filters if filt.channel == "all")
    if graphic:
        lines.append(graphic)
    if scoped:
        for name in ("L", "R"):
            bands = [filt.apo_line() for filt in filters if filt.channel == name]
            if bands:
                lines.extend([f"Channel: {name}", *bands])
        lines.append("Channel: all")
    return lines


def parse_filters(text):
    bands = []
    number = r"([+-]?(?:\d+(?:\.\d*)?|\.\d+))"
    pattern = rf"Filter:\s+ON\s+PK\s+Fc\s+{number}\s+Hz\s+Gain\s+{number}\s+dB\s+Q\s+{number}"
    channel = "all"
    for line in text.splitlines():
        selection = re.fullmatch(r"Channel:\s*(all|L|R)", line, re.IGNORECASE)
        if selection:
            label = selection.group(1).upper()
            channel = label if label in ("L", "R") else "all"
            continue
        match = re.fullmatch(pattern, line, re.IGNORECASE)
        if match:
            frequency, gain, q = map(float, match.groups())
            if 0 < frequency <= 20000 and abs(gain) <= 24 and 0.1 <= q <= 30:
                bands.append(PeakFilter(frequency, gain, q, channel))
    return bands


def fit_room_filters(f, positions, target, low, high, max_cut=5.0, max_filters=5, fs=48000, trusted=None,
                     channel_groups=(), base_filters=(), total_cut=None):
    """Fit shared prominent peaks on a log-frequency grid.

    Require at least three points. The lower quartile limits cuts to peaks
    supported across positions. The score penalizes pushing any position
    below its original level where it is already close to or below target.
    """
    if len(positions) < 3 or high <= low or max_cut < 0.5 or not max_filters:
        return []
    high = min(high, fs * 0.45)
    if high <= low:
        return []
    grid = np.geomspace(low, high, 360)
    usable = np.ones_like(grid, dtype=bool) if trusted is None else np.interp(grid, f, trusted) > 0.999
    if not usable.any():
        return []
    target_grid = np.interp(grid, f, target)
    groups = channel_groups or (positions,)
    errors = np.stack([[np.interp(grid, f, position) - target_grid for position in group] for group in groups])
    base = combined_response(grid, base_filters, fs)
    errors += base
    common = np.min(np.percentile(errors, 25, axis=1), axis=0)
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
        scores = np.mean((positive ** 2 + 2.5 * loss ** 2)[..., usable], axis=2)
        return (scores.sum(axis=1) + scores[:, 0]) / (scores.shape[1] + 1)

    total = np.zeros_like(grid)
    selected = []
    for _ in range(max_filters):
        before = cost(errors + total)
        best_score, best = 0.0, None
        for filt, shape in candidates:
            if any(abs(np.log2(filt.frequency / used.frequency)) < 0.15 for used in selected):
                continue
            candidate = total + shape
            if (candidate + base).min() < -min(8.0, (total_cut if total_cut is not None else max_cut) + 1.0):
                continue
            improvement = before - cost(errors + candidate)
            score = float(improvement.mean())
            if np.all(improvement > 0) and score > best_score:
                best_score, best = score, (filt, shape)
        if best is None or best_score < 0.015:
            break
        filt, shape = best
        selected.append(filt)
        total += shape
    return sorted(selected, key=lambda filt: filt.frequency)


def room_boost_limit(calibrated):
    return 2.0 if calibrated else 1.5


def stereo_groups(positions, channel_checks):
    return (channel_checks[::2], channel_checks[1::2]) if len(positions) and len(channel_checks) == 2 * len(positions) else ()


def fit_auto_room_filters(f, positions, target, low, high, max_cut, fs, calibrated, channel_checks=(), *,
                          max_boost=None, max_filters=5, trusted=None):
    """Allow one small, broad boost when every relevant response supports it."""
    groups = stereo_groups(positions, channel_checks)
    cuts = fit_room_filters(f, positions, target, low, high, max_cut=max_cut, max_filters=max_filters, fs=fs,
                            trusted=trusted, channel_groups=groups)
    if groups and len(cuts) < max_filters:
        slots = max_filters - len(cuts)
        side_bands = []
        for name, group in zip(("L", "R"), groups, strict=True):
            bands = fit_room_filters(
                f, group, target, low, high, max_cut=min(max_cut, 4.0), max_filters=slots,
                fs=fs, trusted=trusted, base_filters=cuts, total_cut=max_cut,
            )
            side_bands.extend(replace(filt, channel=name) for filt in bands)
        cuts += sorted(side_bands, key=lambda filt: filt.gain)[:slots]
        cuts.sort(key=lambda filt: filt.frequency)
    limit = room_boost_limit(calibrated)
    if max_boost is not None:
        limit = min(limit, max_boost)
    # Require useful output below the candidate and measured recovery on both shoulders.
    start = max(80, low * 2 ** 0.62)
    stop = min(240, high / 2 ** 0.62, fs * 0.45 / 2 ** 0.62)
    if limit <= 0 or len(positions) < 3 or len(cuts) >= max_filters or start >= stop:
        return cuts

    grid = np.geomspace(low, min(high, fs * 0.45), 360)
    curves = (*groups[0], *groups[1]) if groups else (*positions, *channel_checks)
    measured = np.stack([np.interp(grid, f, db) for db in curves])
    errors = measured - np.interp(grid, f, target)
    if groups:
        responses = np.stack([combined_response(grid, cuts, fs, name) for name in ("L", "R")])
        baseline = errors + np.repeat(responses, len(positions), axis=0)
    else:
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
    upper_peak: PeakFilter | None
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


BASS_BANDS = ((40, 80), (80, 150), (150, 200))
UPPER_PEAK_MAX_CUT = 1.5
DEFAULT_TARGET_TILT = -0.5
DEFAULT_TREBLE_START = 3000
AUTO_BASS_OFFSET = 1.5


def fit_upper_peak(f, responses, measured_low, measured_high, trusted=None):
    """Find one presence-region peak that is higher than both shoulders in every trace."""
    shoulder = 2 ** 0.45
    low = max(2200, measured_low * shoulder, f[0] * shoulder)
    high = min(6500, measured_high / shoulder, f[-1] / shoulder)
    if high <= low:
        return None
    candidates = np.geomspace(low, high, 180)
    common = np.full(len(candidates), np.inf)
    offsets = (-1 / 12, 0, 1 / 12)
    for response in responses:
        center = np.mean([np.interp(candidates * 2 ** offset, f, response) for offset in offsets], axis=0)
        left = np.interp(candidates / shoulder, f, response)
        right = np.interp(candidates * shoulder, f, response)
        common = np.minimum(common, center - np.maximum(left, right))
    if trusted is not None:
        bad_bins = np.r_[0, np.cumsum(~np.asarray(trusted, dtype=bool))]
        start = np.searchsorted(f, candidates / shoulder, side="left")
        stop = np.searchsorted(f, candidates * shoulder, side="right")
        common[bad_bins[stop] != bad_bins[start]] = -np.inf
    index = int(np.argmax(common))
    if not np.isfinite(common[index]) or common[index] < 2.5:
        return None
    gain = min(UPPER_PEAK_MAX_CUT, 0.35 * common[index])
    return PeakFilter(round(float(candidates[index]), 1), -round(float(gain), 1), 3.5)


def plan_auto_tune(f, responses, measured_low, measured_high, fs, calibrated=False, channel_checks=(), trusted=None,
                   target_shape=None, room_gain=None):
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

    tilt = DEFAULT_TARGET_TILT
    treble_start = DEFAULT_TREBLE_START
    bass_fc = int(np.clip(10 * round(1.4 * search_low / 10), 150, 220))
    bass = 0.0
    usable_bass = band_values(supported, max(65, search_low * 1.12), 175)
    if len(usable_bass):
        # The full offset is available at 90 Hz and below. Fade it to zero by 145 Hz.
        bass = round(float(AUTO_BASS_OFFSET * np.clip((145 - search_low) / 55, 0, 1)), 1)
    if target_shape is not None:
        tilt, bass, bass_fc, treble_start = target_shape
    target = dsp.room_target_db(f, supported, tilt, bass, search_low, bass_fc=bass_fc,
                                treble_start_hz=treble_start, trusted=trusted, room_gain=room_gain)

    excess = band_values(supported - target, search_low, search_high)
    max_cut = round(float(np.clip(np.quantile(excess, 0.93) * 0.85, 2.5, 5.5)), 1) if len(excess) else 2.5
    filters = fit_auto_room_filters(f, responses, target, search_low, search_high, max_cut,
                                    fs, calibrated, channel_checks, trusted=trusted)
    boost = next((p for p in filters if p.gain > 0), None)
    strength = 0
    if filters:
        grid = np.geomspace(search_low, search_high, 360)
        groups = stereo_groups(responses, channel_checks)
        names = ("L", "R") if groups else ("all",)
        data = groups or (responses,)
        errors = np.stack([[np.interp(grid, f, response - target) for response in group] for group in data])
        usable = np.ones_like(grid, dtype=bool)
        if trusted is not None:
            usable = np.interp(grid, f, trusted) > 0.999
        protected = (np.percentile(errors, 25, axis=1) < 1.5) & usable
        bass_masks = [(grid >= start) & (grid < end) for start, end in BASS_BANDS]
        boost_band = np.abs(np.log2(grid / boost.frequency)) <= 0.36 if boost else np.zeros_like(grid, dtype=bool)

        def cost(percent):
            scaled = [replace(p, gain=round(p.gain * percent / 100, 1)) for p in filters]
            gain = np.stack([combined_response(grid, scaled, fs, name) for name in names])
            for gain_row, channel_protection in zip(gain, protected, strict=True):
                for mask in bass_masks:
                    values = gain_row[mask & channel_protection]
                    if len(values) >= 6 and np.mean(values) < -0.75:
                        return float("inf")
            residual = errors + gain[:, None, :]
            excess = np.maximum(residual - 0.6, 0)
            loss = np.maximum(np.minimum(errors, 0) - residual - 0.35, 0)
            shortfall = np.maximum(-residual - 0.6, 0) * boost_band
            scores = np.mean((excess ** 2 + 4 * loss ** 2 + shortfall ** 2)[..., usable], axis=2)
            return float(np.mean((scores.sum(axis=1) + scores[:, 0]) / (scores.shape[1] + 1))
                         + 0.18 * np.mean(np.abs(gain)))

        strength = min((0, 15, 25, 35, 45, 60, 75, 90, 100), key=cost)

    upper_peak = None
    if calibrated and len(responses) >= 3:
        upper_peak = fit_upper_peak(f, (*responses, *channel_checks), measured_low, high, trusted)
    return AutoTunePlan(low, control_high, tilt, bass, max_cut, strength, upper_peak, high,
                        room_boost_limit(calibrated) if boost else 0, bass_fc, treble_start,
                        len(filters))
