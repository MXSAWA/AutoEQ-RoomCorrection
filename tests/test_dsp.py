"""DSP 单元测试（不依赖音频硬件与界面）。"""

from __future__ import annotations

import os
import sys
import unittest

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from room_eq import demo, dsp  # noqa: E402


class TestSweep(unittest.TestCase):
    def test_deconvolution_preserves_delayed_sweep_in_recording_tail(self):
        fs = 48000.
        sweep = dsp.exponential_sweep(fs, duration=0.2)
        delay = len(sweep) + 100
        recorded = np.pad(sweep, (delay, 2000))
        ir = dsp.deconvolve_sweep(recorded, sweep, fs=fs)
        self.assertAlmostEqual(int(np.argmax(np.abs(ir))), delay + len(sweep) - 1, delta=2)

    def test_inverse_filter_yields_impulse(self):
        fs = 48000.0
        sweep = dsp.exponential_sweep(fs, 20.0, 20000.0, duration=2.0, amplitude=0.5)
        inv = dsp.inverse_filter(sweep, 20.0, 20000.0, fs)
        result = dsp.fft_convolve(sweep, inv)
        peak = int(np.argmax(np.abs(result)))
        self.assertAlmostEqual(peak, len(sweep) - 1, delta=int(0.005 * fs))
        ratio = np.max(np.abs(result)) / (np.sqrt(np.mean(result**2)) + 1e-12)
        self.assertGreater(ratio, 20.0)

    def test_invalid_range_raises(self):
        with self.assertRaises(ValueError):
            dsp.exponential_sweep(48000.0, 20.0, 30000.0, 1.0)


class TestPipeline(unittest.TestCase):
    def test_demo_end_to_end(self):
        fs, rec, sweep = demo.demo_measurement()
        ir = dsp.deconvolve_sweep(rec, sweep, 20.0, 20000.0, fs)
        ir = dsp.window_ir(ir, fs)
        f, mag = dsp.magnitude_response(ir, fs)
        db = dsp.normalize_db(f, 20 * np.log10(mag + 1e-12))
        smooth = dsp.smooth_db(f, 10 ** (db / 20), 6)
        smooth = dsp.normalize_db(f, smooth)
        corr = dsp.design_correction(f, smooth, np.zeros_like(f), 12.0, -18.0)
        log_f = np.log(f[f > 0])
        valid = corr[f > 0]

        def at(hz: float) -> float:
            return float(np.interp(np.log(hz), log_f, valid))

        # 125Hz 的 +6dB 共振应被衰减，400Hz 的 -7dB 凹陷应被提升
        self.assertLess(at(125.0), -2.0)
        self.assertGreater(at(400.0), 2.0)

    def test_fir_matches_target(self):
        fs = 48000.0
        f_target = np.array([20.0, 100.0, 1000.0, 10000.0, 20000.0])
        g_target = np.array([-6.0, -3.0, 0.0, 3.0, 6.0])
        h = dsp.fir_from_response(f_target, g_target, fs, ntaps=4096)
        spectrum = np.abs(np.fft.rfft(h, 65536))
        freq = np.fft.rfftfreq(65536, 1 / fs)
        mag_db = 20 * np.log10(spectrum + 1e-12)
        mag_db -= float(np.interp(1000.0, freq, mag_db))
        for hz, want in [(1000.0, 0.0), (100.0, -3.0), (10000.0, 3.0)]:
            got = float(np.interp(hz, freq, mag_db))
            self.assertLess(abs(got - want), 1.0, f"{hz}Hz: got {got:.2f}, want {want}")

    def test_graphic_eq_text(self):
        centers = np.array([20.0, 1000.0, 20000.0])
        gains = np.array([-3.0, 0.5, 2.0])
        text = dsp.graphic_eq_text(centers, gains)
        self.assertTrue(text.startswith("GraphicEQ: "))
        self.assertIn("1000 0.5", text)


class TestFilters(unittest.TestCase):
    def test_low_frequency_protection_blocks_boost_below_limit(self):
        f = np.array([20., 30., 40., 60., 80., 100.])
        corr = dsp.design_correction(f, np.full_like(f, -12.), np.zeros_like(f), f_lo=40.)
        np.testing.assert_array_equal(corr[f <= 40.], 0.)
        self.assertGreater(corr[3], 0.)
        self.assertAlmostEqual(corr[4], 12.)

    def test_apply_fir_matches_convolution(self):
        rng = np.random.default_rng(0)
        x = rng.standard_normal(1000)
        h = np.array([0.2, 0.5, -0.3, 0.1])
        y = dsp.apply_fir(x, h)
        expect = np.convolve(x, h, mode="full")[: len(x)]
        self.assertTrue(np.allclose(y, expect))

    def test_apply_fir_long_signal(self):
        rng = np.random.default_rng(1)
        x = rng.standard_normal(200_000)
        h = rng.standard_normal(1024) * 0.01
        y = dsp.apply_fir(x, h)
        self.assertEqual(len(y), len(x))
        head = np.convolve(x[: 5000 + len(h)], h, mode="full")[:5000]
        self.assertTrue(np.allclose(y[:5000], head, atol=1e-8))

    def test_resample_changes_length_and_keeps_level(self):
        fs_in, fs_out = 48000, 44100
        t = np.arange(fs_in) / fs_in
        x = np.sin(2 * np.pi * 1000 * t).astype(np.float32)
        y = dsp.resample_fft(x, fs_in, fs_out)
        self.assertAlmostEqual(len(y), fs_out, delta=2)
        self.assertGreater(float(np.max(np.abs(y))), 0.8)
        self.assertLess(float(np.max(np.abs(y))), 1.2)


class TestSignals(unittest.TestCase):
    def test_all_signals_generate(self):
        for kind in ("white", "pink", "sweep", "sine"):
            x = dsp.test_signal(kind, 48000, duration=1.0, freq=1000.0)
            self.assertEqual(len(x), 48000)
            self.assertGreater(float(np.max(np.abs(x))), 0.1)
            self.assertLessEqual(float(np.max(np.abs(x))), 0.51)

    def test_sine_frequency(self):
        x = dsp.test_signal("sine", 48000, duration=1.0, freq=1000.0)
        spec = np.abs(np.fft.rfft(x))
        f = np.fft.rfftfreq(len(x), 1 / 48000)
        self.assertLess(abs(f[int(np.argmax(spec))] - 1000.0), 30.0)

    def test_pink_noise_has_more_low_frequency_energy(self):
        white = dsp.test_signal("white", 48000, duration=2.0).astype(np.float64)
        pink = dsp.test_signal("pink", 48000, duration=2.0).astype(np.float64)
        freq = np.fft.rfftfreq(len(white), 1 / 48000)
        lo = (freq > 100) & (freq < 300)
        hi = (freq > 3000) & (freq < 8000)

        def tilt(x):
            power = np.abs(np.fft.rfft(x)) ** 2
            return float(power[lo].mean() / max(power[hi].mean(), 1e-20))

        self.assertGreater(tilt(pink), tilt(white))


if __name__ == "__main__":
    unittest.main()
