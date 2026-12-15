"""Compare main-seat sweeps with one reference, independent of plot zoom and smoothing."""
from dataclasses import dataclass, replace

import numpy as np

from . import tuning


@dataclass
class Evidence:
    frequencies: np.ndarray
    valid: np.ndarray
    original: np.ndarray
    estimated: np.ndarray
    observed: np.ndarray
    target: np.ndarray
    status: str

    @property
    def matched(self):
        return self.status == "实测相符"

    def score(self, values, valid=None):
        mask = self.valid if valid is None else valid
        return np.sqrt(np.mean((values[:, mask] - self.target[mask]) ** 2, axis=1))

    @property
    def outcome(self):
        change = self.score(self.observed) - self.score(self.original)
        if np.max(change) > .25:
            return "有声道偏差增大"
        return "更接近目标" if change.mean() < -.15 else "改善不明显"

    @property
    def label(self):
        return self.status + " · " + self.outcome

    def improves(self, previous):
        if (not self.matched or not previous.matched or
                not np.array_equal(self.frequencies, previous.frequencies) or
                not np.allclose(self.target, previous.target) or
                self.observed.shape != previous.observed.shape):
            return False
        common = previous.valid & self.valid
        if common.sum() < .95 * previous.valid.sum():
            return False
        delta = self.score(self.observed, common) - previous.score(previous.observed, common)
        return bool(delta.mean() <= -.15 and delta.max() <= .05)


def check_response(expected, measured):
    """Check shape independently of broadband attenuation and reject level drift."""
    statuses = []
    for model, actual in zip(expected, measured, strict=True):
        error = actual - model
        if not np.isfinite(error).all() or abs(np.median(error)) > 1.5:
            return "电平或测量条件异常"
        model = model - np.median(model)
        actual = actual - np.median(actual)
        changed = np.abs(model) >= 1
        if changed.sum() < 4:
            statuses.append("变化不足以验证")
            continue
        rms = np.sqrt(np.mean((actual[changed] - model[changed]) ** 2))
        size = np.sqrt(np.mean(actual[changed] ** 2))
        if rms > 2 or rms >= .75 * size:
            return "实测不符"
        statuses.append("实测相符")
    return "实测相符" if all(s == "实测相符" for s in statuses) else "变化不足以验证"


def snapshot(window):
    target = (window.current_eq or {}).get("target")
    return (window._measurement_setup(), id(window.mic_calibration), id(window._repeat_measurement),
            window.spin_low_limit.value(), None if target is None else np.asarray(target).tobytes())


def describe(e):
    before, after = e.score(e.original), e.score(e.observed)
    names = ("左", "右") if len(before) == 2 else ("合并",)
    scores = " · ".join(f"{name} {a:.2f} → {b:.2f} dB" for name, a, b in zip(names, before, after))
    return (f"{e.label}\n主听位目标偏差 RMS · {scores}\n"
            f"{e.frequencies[0]:.0f}–{e.frequencies[-1]:.0f} Hz · 可信频点 {e.valid.mean():.0%} · "
            "1/12 倍频程。已扣除前级衰减，仅比较频响，不代表主观喜好或延时准确度。")


def evaluate(window, after):
    base, eq = window.measurement, window.current_eq
    if not base or not eq or eq.get("target") is None:
        return None
    if any(p.get("capture_reference_db") is None for p in (base, after)):
        return None
    if after.get("setup") != base.get("setup") or after.get("fs") != base.get("fs"):
        return None
    if after.get("channels") != base.get("channels"):
        return None
    stereo = base.get("channels") == 2
    if stereo and any(p.get("channel_db") is None or len(p["channel_db"]) != 2 for p in (base, after)):
        return None
    single = bool(window._auto_plan and window._auto_plan.single_position)
    low, high = window._measured_band(single_position=single)
    low = max(low, window.spin_low_limit.value(), after["f0"])
    high = min(high, after["f1"], base["fs"] * .45)
    if window._auto_plan:
        high = min(high, window._auto_plan.tone_high_hz)
    if high <= low:
        return None
    f = np.geomspace(low, high, 480)
    trusted, _ = window._measurement_evidence(base["f"], single_position=single)
    valid = tuning.trusted_bins(f, after.get("snr"), low, high)
    if trusted is not None:
        valid &= np.interp(f, base["f"], trusted) > .999
    if valid.mean() < .6:
        return None
    reference = window._response_reference(12)

    def curves(point, filters=(), graphic=None, balance=(0, 0)):
        return np.array([np.interp(f, point["f"], window._smoothed_response(
            point, 12, filters, graphic, ch, balance)) - reference for ch in (("L", "R") if stereo else ("all",))])

    original = curves(base)
    estimated = curves(base, eq["filters"], (eq["centers"], eq["gains"]), eq["balance_db"])
    observed = curves(after) + after["capture_reference_db"] - base["capture_reference_db"] - eq["preamp"]
    if not np.isfinite([original, estimated, observed]).all():
        return None
    status = check_response((estimated - original)[:, valid], (observed - original)[:, valid])
    return Evidence(f, valid, original, estimated, observed, np.interp(f, base["f"], eq["target"]), status)


def suggest(evidence, banks, strengths, fs):
    """Only reduce existing automatic filters. Never add boosts to chase a residual."""
    if not evidence or not evidence.matched:
        return None
    labels = ("L", "R") if len(evidence.observed) == 2 else ("all",)
    f = evidence.frequencies
    changes = []
    for bank, strength in zip(banks, strengths, strict=True):
        def response(factor):
            scaled = [replace(p, gain=round(p.gain * factor, 1)) for p in bank]
            return np.array([tuning.combined_response(f, scaled, fs, c) for c in labels])
        original = response(1)
        options = [(strength, np.zeros_like(original))]
        if strength and bank:
            for factor in (.85, .7, .5):
                value = round(strength * factor)
                options.append((value, response(value / strength) - original))
        changes.append(options)
    before = evidence.score(evidence.observed)
    best, result = .15, None
    for a, bass in changes[0]:
        for b, treble in changes[1]:
            delta = bass + treble
            if np.max(np.abs(delta)) > 3:
                continue
            benefit = before - evidence.score(evidence.observed + delta)
            if benefit.min() >= -.03 and benefit.mean() > best:
                best, result = benefit.mean(), (a, b)
    return result
