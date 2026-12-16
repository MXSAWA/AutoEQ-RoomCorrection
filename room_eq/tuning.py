"""Fit parametric EQ for a main seat or a group of listening positions."""

from dataclasses import dataclass, replace
import re

import numpy as np

from . import dsp

MIN_BAND_SNR = 14.0
MAIN_SEAT_ROOM_CUT_DB = 8.0
MAIN_SEAT_ROOM_BOOST_DB = 5.0
MAIN_SEAT_ROOM_FILTERS = 6
MAIN_SEAT_SPECTRAL_CUT_DB = 10.0
MAIN_SEAT_SPECTRAL_BOOST_DB = 6.0
MAIN_SEAT_SPECTRAL_FILTERS = 12
REGION_ROOM_CUT_DB = 8.0
REGION_ROOM_BOOST_DB = 4.0
REGION_ROOM_FILTERS = 6
REGION_SPECTRAL_CUT_DB = 9.0
REGION_SPECTRAL_BOOST_DB = 5.0
REGION_SPECTRAL_FILTERS = 10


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


def balance_apo_line(balance, polarity=(1, 1)):
    left, right = (sign * 10 ** (db / 20) for db, sign in zip(balance, polarity, strict=True))
    return f"Copy: L={left:.8f}*L R={right:.8f}*R"


def _parse_stereo_copy(text):
    left = right = 1.0
    for match in re.finditer(r"^Copy: L=(-?\d+\.\d+)\*L R=(-?\d+\.\d+)\*R$", text, re.MULTILINE):
        left_gain, right_gain = map(float, match.groups())
        if 0 < abs(left_gain) <= 1 and 0 < abs(right_gain) <= 1:
            left *= left_gain
            right *= right_gain
    return left, right


def parse_balance_db(text):
    return tuple(round(20 * np.log10(abs(gain)), 2) for gain in _parse_stereo_copy(text))


def parse_polarity(text):
    return tuple(-1 if gain < 0 else 1 for gain in _parse_stereo_copy(text))


def split_spatial_position(text, preamp):
    """Recover the saved correction and headroom before adding the position layer."""
    marker = re.search(r"^# RoomEQ spatial: (-?\d+) (-?\d+) (-?\d+\.\d+)$", text, re.MULTILINE)
    if marker:
        x, y, original_preamp = marker.groups()
        return text[:marker.start()].rstrip(), float(original_preamp), (int(x), int(y))
    return text, preamp, (0, 0)


def with_spatial_position(text, preamp, position, fs):
    """Replace the position layer while keeping the existing correction intact."""
    base, base_preamp, _ = split_spatial_position(text, preamp)
    x, y = position
    if not (x or y):
        return base, base_preamp
    elevation = elevation_filters(y)
    lines = [base, f"# RoomEQ spatial: {x} {y} {base_preamp:.1f}", "Channel: all"]
    if x:
        lines.append(balance_apo_line(stereo_balance_db(x)))
    lines.extend(filt.apo_line() for filt in elevation)
    if elevation:
        graphic = next((line for line in base.splitlines() if line.startswith("GraphicEQ:")), "")
        centers, gains = dsp.parse_graphic_eq(graphic) or (np.array([20, 20000]), np.zeros(2))
        preamp = min(base_preamp, required_preamp(centers, gains, [*parse_filters(base), *elevation], fs))
    else:
        preamp = base_preamp
    return "\n".join(lines), preamp


def delay_apo_lines(delay_ms):
    lines = []
    for channel, delay in zip(("L", "R"), delay_ms, strict=True):
        if delay:
            lines.extend((f"Channel: {channel}", f"Delay: {delay:.2f} ms"))
    return [*lines, "Channel: all"] if lines else lines


def parse_delay_ms(text):
    delays = {"L": 0.0, "R": 0.0}
    channel = "all"
    for line in text.splitlines():
        if line.startswith("Channel: "):
            channel = line.removeprefix("Channel: ").strip()
        match = re.fullmatch(r"Delay: (\d+(?:\.\d+)?) ms", line)
        if match and channel in delays:
            delays[channel] += float(match.group(1))
    return delays["L"], delays["R"]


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
    if channel == "all":
        return result
    index = int(channel == "R")
    delay = eq.get("delay_ms", (0, 0))[index]
    sign = eq.get("polarity", (1, 1))[index]
    return dsp.delay_audio(result, fs, delay) * sign * 10 ** (balance[index] / 20)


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


def _fit_seats(f, positions, target, low, high, fs, channel_checks, *,
               max_cut, max_boost, max_filters, trusted, base_filters=(), regional=False):
    """Fit signed PEQ to one seat or equally weighted seats on a log grid."""
    if len(f) == 0 or len(positions) < (3 if regional else 1) or not max_filters or not (max_cut or max_boost):
        return []
    low = max(low, 20, f[0])
    high = min(high, 20000, fs * 0.45, f[-1])
    if high <= low * 1.05:
        return []
    grid = np.geomspace(low, high, 420)
    usable = np.ones(len(grid), dtype=bool) if trusted is None else np.interp(grid, f, trusted) > 0.999
    if usable.sum() < 12:
        return []
    untrusted = ~usable
    has_untrusted = untrusted.any()

    if regional:
        groups = stereo_groups(positions, channel_checks) or (positions,)
    else:
        groups = tuple((curve,) for curve in channel_checks[:2]) if len(channel_checks) >= 2 else (positions[:1],)
    stereo = len(groups) == 2
    names = ("L", "R") if stereo else ("all",)
    base = np.array([combined_response(grid, base_filters, fs, name) for name in names])
    errors = np.array([[np.interp(grid, f, trace - target) for trace in group] for group in groups]) + base[:, None, :]
    scopes = [("all", np.ones(len(names), dtype=bool))]
    if stereo:
        scopes.extend((("L", np.array([True, False])), ("R", np.array([False, True]))))

    # A tenth of a dB is also the resolution of the exported filter bank.
    count = max(4, int(np.ceil(np.log2(high / low) * 24)))
    centers = np.round(np.geomspace(low, high, count), 1)
    centers = centers[(centers >= low) & (centers <= high)]
    if trusted is not None:
        centers = centers[np.interp(centers, f, trusted) > 0.999]
    if not centers.size:
        return []
    qs = (0.55, 0.85, 1.3, 2, 3.2, 5, 8)
    shapes = [(float(center), q) for center in centers for q in qs]
    octaves = np.log2(np.repeat(centers, len(qs)))
    basis = np.array([PeakFilter(center, 1, q).response(grid[usable], fs) for center, q in shapes])
    weights = np.where(grid[usable] >= HIGH_TREBLE_HZ, 1.6, 1.0)
    if regional and errors.shape[1] > 1:
        # Downweight position-sensitive peaks without dropping a seat from the fit.
        spread = np.std(errors[..., usable], axis=1).mean(axis=0)
        weights *= .55 + .45 / (1 + (spread / 3.) ** 2)
    norm = (basis ** 2) @ weights
    boost_limit = np.where(np.tile(qs, len(centers)) <= 3.2, max_boost, 0) if regional else max_boost
    majority = errors.shape[1] // 2 + 1
    # A shared correction can trade a little performance at one seat for a larger
    # improvement elsewhere. Bound the accumulated cost of that trade at each seat.
    seat_limit = (np.sqrt(np.average(errors[..., usable] ** 2, weights=weights, axis=-1)) + 0.75) ** 2
    selected = []
    response = np.zeros_like(base)
    blocked = np.zeros((len(names), len(shapes)), dtype=bool)
    for _ in range(max_filters):
        residual = (errors + response[:, None, :])[..., usable]
        projection = -np.einsum("cpf,kf->cpk", residual * weights, basis)
        best = None
        best_score = 0.012
        for name, mask in scopes:
            coefficients = projection[mask]
            gain = np.round(np.clip(coefficients.mean(axis=(0, 1)) / norm, -max_cut, boost_limit), 1)
            scope_base = base[mask]
            lower = min(-max_cut - 3.0, scope_base.min())
            upper = max(max_boost + 1.0, scope_base.max())
            # Rank candidates with the linear approximation, then score the exact RBJ response.
            estimate = np.full(len(shapes), -np.inf)
            fractions = (1.0, 0.6)
            for fraction in fractions if regional else fractions[:1]:
                trial = gain * fraction
                benefit = trial * (2 * coefficients - trial * norm)
                supported = ((benefit > 0).sum(axis=1) >= majority).all(axis=0)
                estimate[supported] = np.maximum(estimate[supported], benefit.mean(axis=1).min(axis=0)[supported])
            estimate[blocked[mask].any(axis=0)] = -np.inf
            for index in np.argsort(estimate)[-10:][::-1]:
                if estimate[index] <= 0:
                    break
                center, q = shapes[index]
                for fraction in fractions:
                    filt = PeakFilter(center, round(float(gain[index]) * fraction, 1), q, name)
                    shape = filt.response(grid, fs)
                    corrected = response[mask] + shape
                    total = corrected + scope_base
                    if total.max() > upper or total.min() < lower:
                        continue
                    if has_untrusted and np.max(np.abs(corrected[:, untrusted])) > 1.5:
                        continue
                    remaining = errors[mask][..., usable] + corrected[:, None, usable]
                    remaining_cost = remaining ** 2
                    if regional and np.any(np.average(remaining_cost, weights=weights, axis=-1) > seat_limit[mask]):
                        continue
                    benefit = np.mean((residual[mask] ** 2 - remaining_cost) * weights, axis=-1)
                    if not np.all((benefit > 0).sum(axis=1) >= majority):
                        continue
                    score = benefit.mean(axis=1)
                    if np.all(score > 0) and score.sum() > best_score:
                        best = filt, index, mask, corrected
                        best_score = float(score.sum())
        if best is None:
            break
        filt, index, mask, corrected = best
        response[mask] = corrected
        blocked[mask] |= np.abs(octaves - octaves[index]) < 1 / 12
        selected.append(filt)
    # Revisit earlier choices after the interacting filters have been added.
    selected = polish_bank(selected, grid, fs, errors, base, response, names, usable,
                           weights, max_cut, max_boost, regional)
    return sorted(selected, key=lambda filt: filt.frequency)


def polish_bank(filters, grid, fs, errors, base, response, names, usable, weights,
                max_cut, max_boost, regional):
    """Bounded coordinate descent on actual channel responses, with per-seat guards."""
    bank = list(filters)
    response = response.copy()
    baseline = errors[..., usable]
    mask_bad = ~usable
    # Emphasise the presence region mildly, while retaining the treble weights.
    weight = weights * (1 + .2 * np.exp(-.5 * np.log2(grid[usable] / 2400) ** 2))
    weight /= weight.sum()

    def cost(curves):
        err = baseline + curves[:, None, usable]
        per_seat = np.sqrt((err ** 2) @ weight)
        mismatch = ((err[0] - err[1]) ** 2 @ weight).mean() if len(names) == 2 else 0.
        # Penalise extra positive headroom and excessive boost in overlapping bands.
        boost = max(0., float(np.max(curves + base)))
        return per_seat, np.mean(per_seat ** 2) + .08 * mismatch + .003 * boost ** 2

    initial, score = cost(response)
    raw_error = np.mean((baseline + response[:, None, usable]) ** 2)
    limits = initial + (.05 if regional else .015)
    for step in (.6, .2):
        for i, filt in enumerate(bank):
            if not filt.gain:
                continue
            mask = np.array([filt.channel in ("all", ch) for ch in names])
            rest = response.copy()
            rest[mask] -= filt.response(grid, fs)
            # Preserve the sign and centre support established by the first pass.
            variants = [replace(filt, gain=round(filt.gain + delta, 1)) for delta in (-step, step)]
            variants += [replace(filt, q=round(filt.q * factor, 2)) for factor in (.88, 1.12)]
            if abs(filt.gain) <= 1:
                variants.append(replace(filt, gain=0))
            for trial in variants:
                if not -max_cut <= trial.gain <= max_boost or trial.gain * filt.gain < 0:
                    continue
                if not .5 <= trial.q <= (3.2 if regional and trial.gain > 0 else 8):
                    continue
                candidate = rest.copy()
                candidate[mask] += trial.response(grid, fs)
                total = candidate + base
                if (total.max() > max(max_boost + 1, base.max()) + 1e-7
                        or total.min() < min(-max_cut - 3, base.min()) - 1e-7
                        or (mask_bad.any() and np.max(abs(candidate[:, mask_bad])) > 1.5)):
                    continue
                seats, value = cost(candidate)
                if value < score - 1e-5 and (seats <= limits).all():
                    raw = np.mean((baseline + candidate[:, None, usable]) ** 2)
                    if raw <= raw_error:
                        raw_error = raw
                        score, response, bank[i] = value, candidate, trial
    return [p for p in bank if p.gain]


def fit_listening_position(f, positions, target, low, high, max_cut, fs, calibrated, channel_checks=(), *,
                           max_boost=None, max_filters=6, trusted=None, repeated=False, single_position=False,
                           regional=False):
    """Fit the main seat per channel. Nearby seats and repeats qualify peaks."""
    if single_position or regional:
        default_boost = REGION_ROOM_BOOST_DB if regional else MAIN_SEAT_ROOM_BOOST_DB
        return _fit_seats(f, positions, target, low, high, fs, channel_checks, max_cut=max_cut,
                          max_boost=default_boost if max_boost is None else max_boost,
                          max_filters=max_filters, trusted=trusted, regional=regional)
    from scipy.optimize import least_squares
    from scipy.signal import find_peaks

    high = min(high, fs * 0.45)
    if len(positions) < 3 or high <= low or not max_filters:
        return []
    max_cut = np.floor(max_cut * 10 + 1e-8) / 10
    grid = np.geomspace(low, high, 360)
    log_grid = np.log2(grid)
    usable = np.ones_like(grid, dtype=bool) if trusted is None else np.interp(grid, f, trusted) > 0.999
    if not usable.any():
        return []
    groups = stereo_groups(positions, channel_checks) or (positions,)
    names = ("L", "R") if len(groups) == 2 else ("all",)
    errors = np.stack([[np.interp(grid, f, db - target) for db in group] for group in groups])
    primary = errors[:, 0]
    protected = np.minimum(primary, 0) - 0.4
    channel_masks = {name: np.array([name in ("all", ch) for ch in names]) for name in (*names, "all")}

    def residual(response):
        corrected = primary + response
        excess = np.maximum(corrected - 0.35, 0)
        loss = np.maximum(protected - corrected, 0)
        return np.stack((excess[:, usable], 1.8 * loss[:, usable], 0.19 * response[:, usable]))

    seeds = []
    for name, traces in zip(names, errors, strict=True):
        indexes, _ = find_peaks(traces[0], height=2.2, prominence=1.6)
        for index in indexes:
            offset = log_grid - log_grid[index]
            region = np.abs(offset) <= 0.22
            if grid[index] < low * 1.08 or grid[index] > high / 1.08 or not usable[region].all():
                continue
            near = np.abs(offset) <= 1 / 12
            shoulders = [np.interp(log_grid[index] + step, log_grid, trace)
                         for trace in traces for step in (-0.28, 0.28)]
            local_prominence = np.max(traces[:, near], axis=1) - np.max(np.reshape(shoulders, (-1, 2)), axis=1)
            corroborated = np.any((local_prominence[1:] >= 0.8) & (traces[1:, near].max(axis=1) >= 1.2))
            if local_prominence[0] >= 1.4 and (corroborated or repeated):
                seeds.append((name, index))

    candidates = []
    for name, index in seeds:
        frequency = round(float(grid[index]), 1)
        channels = [name]
        if name == "L" and any(ch == "R" and abs(log_grid[j] - log_grid[index]) <= 1 / 14
                               and abs(primary[0, index] - primary[1, j]) <= 1 for ch, j in seeds):
            channels.insert(0, "all")
        peak = min(max_cut, float(primary[channel_masks[name], index].max()))
        if peak < 0.5:
            continue
        q_values = (1.4, 2.2, 3.5, 5.5)
        if frequency < 200:
            q_values += (8, 12)
        for channel in channels:
            for q in q_values:
                for fraction in (0.55, 0.8, 1):
                    filt = PeakFilter(frequency, -round(fraction * peak, 1), q, channel)
                    shape = channel_masks[channel][:, None] * filt.response(grid, fs)
                    candidates.append((filt, shape))

    def channel_score(response):
        return np.mean(residual(response) ** 2, axis=(0, 2))

    response = np.zeros_like(primary)
    selected = []
    for _ in range(max_filters):
        before = channel_score(response)
        best, best_improvement = None, 0.006
        for filt, shape in candidates:
            mask = channel_masks[filt.channel]
            if any(abs(np.log2(filt.frequency / other.frequency)) < 1 / 8
                   and np.any(mask & channel_masks[other.channel]) for other in selected):
                continue
            corrected = response + shape
            if corrected.min() < -min(9, max_cut + 2):
                continue
            improvement = before - channel_score(corrected)
            if np.all(improvement[mask] > 0) and improvement.sum() > best_improvement:
                best, best_improvement = (filt, corrected), float(improvement.sum())
        if best is None:
            break
        filt, response = best
        selected.append(filt)

    if selected:
        def bank(params):
            return [PeakFilter(fc, gain, q, filt.channel)
                    for (fc, gain, q), filt in zip(params.reshape(-1, 3), selected, strict=True)]

        def curve(filters):
            return np.stack([combined_response(grid, filters, fs, channel) for channel in names])

        def objective(params):
            shape = curve(bank(params))
            overflow = np.maximum(-shape - min(9, max_cut + 2), 0)
            return np.r_[residual(shape).ravel(), (3 * overflow).ravel()]

        initial = [(p.frequency, p.gain, p.q) for p in selected]
        lower = [(max(low, p.frequency / 1.07), -max_cut, 1.4) for p in selected]
        upper = [(min(high, p.frequency * 1.07), 0,
                  12 if p.frequency < 200 else 5.5) for p in selected]
        refined = least_squares(objective, np.ravel(initial), bounds=(np.ravel(lower), np.ravel(upper)), max_nfev=32)
        optimized = [PeakFilter(round(p.frequency, 1), round(p.gain, 1), round(p.q, 2), p.channel)
                     for p in bank(refined.x) if round(p.gain, 1)]
        adjusted = curve(optimized)
        original_score = channel_score(response)
        updated_score = channel_score(adjusted)
        if (adjusted.min() >= -min(9, max_cut + 2) and updated_score.sum() < original_score.sum()
                and np.all(updated_score <= original_score + 0.002)):
            selected, response = optimized, adjusted

    if len(selected) < max_filters and (max_boost is None or max_boost > 0):
        boosts = fit_auto_room_filters(f, positions, target, low, high, 0, fs, calibrated, channel_checks,
                                       max_boost=max_boost, max_filters=1, trusted=trusted)
        if boosts:
            corrected = (primary + response)[:, usable]
            lifted = corrected + boosts[0].response(grid[usable], fs)
            if np.all(np.mean(lifted ** 2, axis=1) < np.mean(corrected ** 2, axis=1)):
                selected.extend(boosts)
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
    tone_high_hz: float
    max_boost: float
    bass_fc: int
    treble_start_hz: int
    max_filters: int
    single_position: bool = False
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
DEFAULT_TARGET_TILT = -0.5
DEFAULT_TREBLE_START = 3000
AUTO_BASS_OFFSET = 1.5
HIGH_TREBLE_HZ = 5000
MAX_SPECTRAL_LIFT_DB = 1.5


def _supported_treble_dip(errors, offset, usable):
    """Require a broad deficit and reject a sharp null inside its floor."""
    band = np.abs(offset) <= 1 / 3
    if not usable[band].all():
        return np.zeros(errors.shape[0], dtype=bool)
    levels = errors[..., band]
    floor, upper = np.quantile(levels, (0.25, 0.8), axis=-1)
    minimum = levels.min(axis=-1)
    return ((upper <= -2.5) & (minimum >= -12) & (minimum >= floor - 3)).all(axis=1)


def fit_spectral_filters(f, positions, target, low, high, fs, calibrated, channel_checks=(), *,
                         trusted=None, base_filters=(), max_filters=6, single_position=False, regional=False):
    """Correct persistent tonal errors above the room-EQ range."""
    if single_position or regional:
        return _fit_seats(f, positions, target, low, high, fs, channel_checks,
                          max_cut=REGION_SPECTRAL_CUT_DB if regional else MAIN_SEAT_SPECTRAL_CUT_DB,
                          max_boost=REGION_SPECTRAL_BOOST_DB if regional else MAIN_SEAT_SPECTRAL_BOOST_DB,
                          max_filters=max_filters, trusted=trusted, base_filters=base_filters, regional=regional)
    high = min(high, 20000, fs * 0.45, f[-1])
    low = max(low, f[0], 200)
    if len(positions) < 3 or high <= low * 1.35 or not max_filters:
        return []
    grid = np.geomspace(low, high, 360)
    octave = np.log2(grid)
    usable = np.ones(len(grid), dtype=bool) if trusted is None else np.interp(grid, f, trusted) > 0.999
    if usable.sum() < 12:
        return []
    untrusted = ~usable
    has_untrusted = untrusted.any()
    groups = stereo_groups(positions, channel_checks) or (positions,)
    names = ("L", "R") if len(groups) == 2 else ("all",)
    masks = {name: np.array([name in ("all", ch) for ch in names]) for name in (*names, "all")}
    original = np.array([[np.interp(grid, f, curve - target) for curve in group] for group in groups])
    base = np.array([combined_response(grid, base_filters, fs, name) for name in names])
    errors = original + base[:, None, :]
    widths = ((0.65, 0.38), (1, 0.30), (1.65, 0.21), (2.6, 0.14), (3.8, 0.11))
    high_bins = usable & (grid >= HIGH_TREBLE_HZ)
    weight_treble = high_bins.sum() >= 12
    candidates = []
    for index in range(0, len(grid), 5):
        center = grid[index]
        offset = octave - octave[index]
        in_treble = center >= HIGH_TREBLE_HZ
        for q, half_width in widths:
            if center < low * 2 ** (half_width / 2) or center > high / 2 ** half_width:
                continue
            core = np.abs(offset) <= half_width
            if not usable[core].all():
                continue
            values = errors[..., core]
            median = np.median(values, axis=-1)
            cut_evidence = np.quantile(values, 0.2, axis=-1)
            supported = cut_evidence.min(axis=1)
            if calibrated and in_treble and q <= 1.65 and cut_evidence.shape[1] > 1:
                neighbors = np.sort(cut_evidence[:, 1:], axis=1)
                supported = np.minimum(cut_evidence[:, 0], neighbors[:, neighbors.shape[1] // 2])
            cuts = np.maximum(0, supported - 0.55)
            lifts = np.maximum(0, -np.quantile(values, 0.8, axis=-1).max(axis=1) - 0.7)

            shoulders_offset = max(half_width * 1.4, 0.36)
            shoulder_bins = np.array([np.argmin(np.abs(offset + shoulders_offset)),
                                      np.argmin(np.abs(offset - shoulders_offset))])
            shoulders_fit = (low * 2 ** shoulders_offset <= center <= high / 2 ** shoulders_offset
                             and usable[shoulder_bins].all())
            if not calibrated:
                # An uncalibrated microphone can support a local cut, but not a
                # broad tonal judgment about the speaker or any automatic lift.
                if not shoulders_fit or q < 1.65:
                    continue
                prominent = (median - errors[..., shoulder_bins].max(axis=-1)).min(axis=1)
                cuts = np.where(prominent >= 1.2, np.minimum(cuts, 1.0), 0)
            else:
                cuts = np.minimum(cuts, 2.5)

            if calibrated and q <= 1.65:
                recovery = (errors[..., shoulder_bins].min(axis=-1) - median).min(axis=1)
                recoverable = (recovery >= 0.6) & shoulders_fit
                broad_treble = recoverable & _supported_treble_dip(errors, offset, usable) if in_treble else False
                # Shelf-like deficits can persist to the measured edge, with
                # no recovery on the right. Require a measured plateau before
                # allowing a lift and keep the headroom limit below 1 dB.
                tail = (offset >= 0.30) & (offset <= 0.55)
                if in_treble and high >= center * 2 ** 0.55 and tail.any() and usable[tail].all():
                    tail_level = np.median(errors[..., tail], axis=-1)
                    plateau = ((np.abs(tail_level - median) < 1.25) & (tail_level < -0.7)
                               & (median > -5.0)).all(axis=1)
                    recoverable |= plateau
                deep = values.min(axis=(1, 2)) < -7
                limit = np.where(broad_treble, MAX_SPECTRAL_LIFT_DB, 1.0)
                lifts = np.where(recoverable & (~deep | broad_treble), np.minimum(lifts, limit), 0)
            else:
                lifts.fill(0)

            for name, mask in masks.items():
                for cap in (-cuts[mask].min(), lifts[mask].min()):
                    if abs(cap) < 0.5:
                        continue
                    for proportion in (0.6, 1.0):
                        gain = round(float(cap) * proportion, 1)
                        filt = PeakFilter(round(float(center), 1), gain, q, name)
                        shape = mask[:, None] * filt.response(grid, fs)
                        candidates.append((filt, shape, mask))

    def score(change):
        residual = errors + change[:, None, :]
        # Ignore the first fraction of a dB and make already-small errors
        # expensive to worsen. The main position carries most of the weight.
        error = np.minimum(np.maximum(np.abs(residual) - 0.4, 0), 8)
        excess = np.maximum(np.abs(residual) - np.maximum(np.abs(errors), 0.75), 0)
        penalties = error ** 2 + 2 * excess ** 2
        cost = np.mean(penalties[..., usable], axis=-1)
        if weight_treble:
            cost = 0.70 * cost + 0.30 * np.mean(penalties[..., high_bins], axis=-1)
        return 0.75 * cost[:, 0] + 0.25 * np.mean(cost, axis=1)

    selected = []
    change = np.zeros_like(base)
    before = score(change)
    max_cut = 4.0 if calibrated else 1.5
    for _ in range(max_filters):
        best, improvement = None, 0.012
        high_candidate, high_improvement = None, improvement
        reserve_treble = len(selected) == max_filters - 1 and not any(p.frequency >= HIGH_TREBLE_HZ for p in selected)
        for filt, shape, mask in candidates:
            if any(abs(np.log2(filt.frequency / p.frequency)) < 1 / 6 and np.any(mask & masks[p.channel])
                   for p in selected):
                continue
            corrected = change + shape
            if corrected.min() < -max_cut or corrected.max() > MAX_SPECTRAL_LIFT_DB:
                continue
            if has_untrusted and np.max(np.abs(corrected[:, untrusted])) > 0.8:
                continue
            after = score(corrected)
            difference = before - after
            if not np.all(difference[mask] > 0):
                continue
            benefit = float(difference.sum())
            if benefit > improvement:
                best, improvement = (filt, corrected, after), benefit
            if reserve_treble and filt.frequency >= HIGH_TREBLE_HZ and benefit > high_improvement:
                high_candidate, high_improvement = (filt, corrected, after), benefit
        best = high_candidate or best
        if best is None:
            break
        filt, change, before = best
        selected.append(filt)
    return sorted(selected, key=lambda filt: filt.frequency)


def plan_auto_tune(f, responses, measured_low, measured_high, fs, calibrated=False, channel_checks=(), trusted=None,
                   target_shape=None, room_gain=None, repeated=False, single_position=False):
    """Derive a descending target and PEQ settings from measured responses."""
    _, supported, upper = dsp.spatial_room_response(responses)
    high = int(min(measured_high, 20000, fs * 0.45, f[-1]))
    floor = min(200, max(20, measured_low))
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

    regional = not single_position and len(responses) >= 3
    max_cut = REGION_ROOM_CUT_DB if regional else MAIN_SEAT_ROOM_CUT_DB if single_position else 3.5
    max_filters = REGION_ROOM_FILTERS if regional else MAIN_SEAT_ROOM_FILTERS
    max_boost = REGION_ROOM_BOOST_DB if regional else MAIN_SEAT_ROOM_BOOST_DB if single_position else 0
    filters = fit_listening_position(f, responses, target, search_low, search_high, max_cut, fs, calibrated,
                                     channel_checks, max_filters=max_filters, trusted=trusted, repeated=repeated,
                                     max_boost=max_boost, single_position=single_position, regional=regional)
    strength = 100 if filters else 0

    return AutoTunePlan(low, control_high, tilt, bass, max_cut, strength, high,
                        max_boost, bass_fc, treble_start,
                        max_filters, single_position=single_position)
