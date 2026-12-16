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
    observed: np.ndarray | None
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


def diagnostics(e):
    """Use the same valid bins for each comparison; no extrapolation into missing bands."""
    f = e.frequencies
    rows, hints = [], []
    columns = [e.original, e.estimated]
    if e.observed is not None:
        columns.append(e.observed)

    def row(name, mask, metric):
        use = mask & e.valid
        if use.sum() >= 8:
            values = [f"{metric(v[:, use], e.target[use]):.2f}" for v in columns]
            rows.append([name, *values, *(["—"] if len(values) == 2 else [])])

    def rms(v, target):
        return np.sqrt(np.mean((v - target) ** 2))

    row("全段偏差", e.valid, rms)
    for label, lo, hi in (("低频", 20, 250), ("中频", 250, 2000),
                          ("存在感", 2000, 6000), ("高频", 6000, 20001)):
        row(f"{label}   {lo}–{min(hi, 20000)} Hz", (f >= lo) & (f < hi), rms)
    if len(e.original) == 2:
        row("左右差异", e.valid, lambda v, _: rms(v[0], v[1]))
        if np.any(e.valid):
            mismatch = np.abs(e.original[0] - e.original[1])
            if np.sqrt(np.mean(mismatch[e.valid] ** 2)) > 3:
                hints.append("左右频响差异较大。检查两侧边界、距离与摆角，再分别复测左右声道。")
    bass = e.valid & (f >= 40) & (f <= 300)
    if bass.sum() >= 8:
        row("低频最大超出量  40–300 Hz", bass, lambda v, t: max(0, np.max(v - t)))
        for name, values in zip(("左", "右") if len(e.original) == 2 else ("主听位",), e.original):
            deviation = values[bass] - e.target[bass]
            peak, dip = np.argmax(deviation), np.argmin(deviation)
            if deviation[peak] > 4:
                hints.append(f"{name} {f[bass][peak]:.0f} Hz 超出目标 {deviation[peak]:.1f} dB。"
                             "可在时域分析中核对该频段的衰减。")
            if deviation[dip] < -7:
                hints.append(f"{name} {f[bass][dip]:.0f} Hz 低于目标 {-deviation[dip]:.1f} dB。"
                             "尝试移动麦克风 10–20 cm 复测，排查位置相关抵消或音箱低频截止。")
    if e.valid.mean() < .8:
        hints.append("有效范围较少，请检查环境噪声、麦克风增益与主听位重复性。")
    if e.observed is not None and not e.matched:
        hints.append("复测未确认预期变化。先核对系统挂载、输出设备及音量，再判断校正效果。")
    return rows, hints


def evaluate(window, after=None):
    base, eq = window.measurement, window.current_eq
    if not base or not eq or eq.get("target") is None:
        return None
    stereo = base.get("channels") == 2
    if not stereo and (any(eq["balance_db"]) or any(p.channel != "all" for p in eq["filters"])):
        return None
    if after is not None:
        if any(p.get("capture_reference_db") is None for p in (base, after)):
            return None
        if any(after.get(k) != base.get(k) for k in ("setup", "fs", "channels")):
            return None
    points = (base, after) if after is not None else (base,)
    if stereo and any(p.get("channel_db") is None or len(p["channel_db"]) != 2 for p in points):
        return None
    single = bool(window._auto_plan and window._auto_plan.single_position)
    low, high = window._measured_band(single_position=single)
    low = max(low, window.spin_low_limit.value(), (after or {}).get("f0", 20))
    high = min(high, (after or {}).get("f1", 20000), base["fs"] * .45)
    if window._auto_plan:
        high = min(high, window._auto_plan.tone_high_hz)
    if high <= low:
        return None
    f = np.geomspace(low, high, 480)
    trusted, _ = window._measurement_evidence(base["f"], single_position=single)
    valid = tuning.trusted_bins(f, (after or {}).get("snr"), low, high)
    if trusted is not None:
        valid &= np.interp(f, base["f"], trusted) > .999
    if valid.sum() < 8 or (after is not None and valid.mean() < .6):
        return None
    reference = window._response_reference(12)

    def curves(point, filters=(), graphic=None, balance=(0, 0)):
        return np.array([np.interp(f, point["f"], window._smoothed_response(
            point, 12, filters, graphic, ch, balance)) - reference for ch in (("L", "R") if stereo else ("all",))])

    original = curves(base)
    estimated = curves(base, eq["filters"], (eq["centers"], eq["gains"]), eq["balance_db"])
    if after is None:
        status = "演示数据" if base.get("demo") else "预估 · 未匹配复测"
        return Evidence(f, valid, original, estimated, None, np.interp(f, base["f"], eq["target"]), status)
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


def residual_filters(e, fs, slots, *, max_cut=2.5, max_boost=1.5):
    """Propose small PEQs from measured residuals on the common trusted grid."""
    if not e or not e.matched or slots <= 0:
        return []
    f = e.frequencies
    valid = e.valid & (f < fs * .45)
    if valid.sum() < 32:
        return []
    names = ("L", "R") if len(e.observed) == 2 else ("all",)
    residual = e.observed - e.target
    accumulated = np.zeros_like(residual)
    before = e.score(e.observed)
    previous = before
    bank = []
    # Actual acoustic peaks can be narrow. Boost only repeatable, broad deficits.
    for _ in range(min(slots, 3)):
        best = None
        benefit = .025
        for ch, name in enumerate(names):
            error = residual[ch] + accumulated[ch]
            # Search distinct peaks instead of spending the candidate budget on one peak.
            peaks = np.argsort(-np.where(valid, abs(error), 0))
            tried = []
            for k in peaks:
                if len(tried) >= 12 or abs(error[k]) < .7 or not valid[k]:
                    break
                fc = round(float(f[k]), 1)
                if any(abs(np.log2(fc / x)) < .22 for x in tried):
                    continue
                tried.append(fc)
                local = abs(np.log2(f / fc)) <= .2
                if not valid[local].all() or local.sum() < 8:
                    continue
                boost = error[k] < 0
                if boost and (max_boost <= 0 or fc < 55 or fc > 14000 or error[k] < -8
                              or np.mean(error[local] < -.6) < .8
                              or np.median(abs(e.observed[ch, local] - e.estimated[ch, local])) > 1.5):
                    continue
                for q in ((.7, 1.3, 2) if boost else (.7, 1.3, 2, 4)):
                    basis = tuning.PeakFilter(fc, 1., q, name).response(f, fs)
                    b = basis[valid]
                    gain = round(float(np.clip(-(error[valid] @ b) / (b @ b),
                                               -min(2.5, max_cut), min(1.5, max_boost))), 1)
                    if abs(gain) < .4 or gain * error[k] >= 0:
                        continue
                    trial = tuning.PeakFilter(fc, gain, q, name)
                    if trial in bank:
                        continue
                    delta = accumulated.copy()
                    delta[ch] += trial.response(f, fs)
                    if np.max(abs(delta)) > 2.75 or np.any(abs(delta[:, ~valid]) > .6):
                        continue
                    scores = e.score(e.observed + delta)
                    reduction = (previous - scores).mean()
                    if reduction > benefit and (scores <= previous + .01).all():
                        best, benefit = (trial, delta, scores), reduction
        if best is None:
            break
        trial, accumulated, previous = best
        bank.append(trial)
    return bank if (before - previous).mean() >= .15 else []
