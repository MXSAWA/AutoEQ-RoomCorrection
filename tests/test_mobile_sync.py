"""手机和 PC 使用独立时钟时的合成声学回路测试。"""

import unittest

import numpy as np
from scipy.signal import resample_poly

from room_eq import audio, dsp, mobile_sync


class TestMobileSync(unittest.TestCase):
    rate = 48000

    def test_right_only_keeps_left_silent_and_level_check_uncontaminated(self):
        fs = self.rate
        lead = round(0.75 * fs)
        sweep = dsp.exponential_sweep(fs, 20, 20000, 1.5, 0.12)
        playback = np.zeros((lead + len(sweep) + round(0.6 * fs), 2), np.float32)
        playback[lead:lead + len(sweep), 1] = sweep
        output = mobile_sync.wrap(playback, fs)
        self.assertEqual(output.dtype, np.float32)
        self.assertFalse(output[:, 0].any())
        self.assertEqual(np.max(np.abs(output)), np.max(np.abs(sweep)))
        rec = np.pad(-0.25 * output[:, 1], (14231, 1783))
        aligned = mobile_sync.align(rec[:, None], fs, playback, fs)
        np.testing.assert_array_equal(aligned, -0.25 * playback[:, 1])
        self.assertFalse(dsp.sweep_noise_sample(aligned, fs, lead).any())

    def test_phone_rate_and_drift_preserve_frequency_response_and_stereo_timing(self):
        fs = self.rate
        lead = round(0.75 * fs)
        sweep = dsp.exponential_sweep(fs, 20, 20000, 3, 0.5)
        before_probes = lead + len(sweep) + round(1.5 * fs)
        probe, spacing, tail = audio.timing_signal(fs)
        playback = np.zeros((before_probes + 4 * spacing + tail, 2), np.float32)
        playback[lead:lead + len(sweep), 0] = sweep
        for index, speaker in enumerate(audio.TIMING_CHANNELS):
            start = before_probes + index * spacing
            playback[start:start + len(probe), speaker] = probe * 0.275

        def room(signal, lag):
            mono = signal[:, 0] * 0.3 + np.roll(signal[:, 1], lag) * 0.24
            return mono + 0.6 * np.roll(mono, 730) + 0.24 * np.roll(mono, 1234)

        def response(samples):
            ir = dsp.window_ir(dsp.deconvolve_sweep(samples, sweep, 20, 20000, fs), fs)
            f, mag = dsp.magnitude_response(ir, fs)
            return dsp.normalize_db(f, dsp.smooth_db(f, mag))[(f > 70) & (f < 18500)]

        output = mobile_sync.wrap(playback, fs)
        expected = response(room(playback[:before_probes], 0))
        # 44.1 kHz 手机快 272 ppm、48 kHz 手机慢 400 ppm，右声道分别先到、后到。
        for rate, up, down, lag in [(44100, 919, 1000, -61), (48000, 2499, 2500, 72)]:
            with self.subTest(rate=rate):
                rec = resample_poly(room(output, lag), up, down)
                rec = np.pad(rec, (round(0.43 * rate), round(0.22 * rate)))
                rec += np.random.default_rng(42).normal(0, 0.0007, len(rec))
                aligned = mobile_sync.align(rec, rate, playback, fs)
                self.assertEqual(aligned.shape, (len(playback),))
                self.assertEqual(aligned.dtype, np.float32)
                delay = audio.stereo_arrival_difference(aligned[before_probes:], fs)
                self.assertAlmostEqual(delay, 1000 * lag / fs, delta=0.02)
                np.testing.assert_allclose(response(aligned[:before_probes]), expected, atol=0.15)

    def test_rejects_missing_marker_noise_and_recording_interruptions(self):
        fs = self.rate
        playback = dsp.exponential_sweep(fs, 20, 20000, 1.0, 0.2)
        output = mobile_sync.wrap(playback, fs)[:, 0]
        middle = len(output) // 2
        for name, recording in {
            "missing end": np.r_[output[:-fs // 3], np.zeros(fs // 3)],
            "too short": output[:middle],
            "silence": np.zeros_like(output),
            "noise": np.random.default_rng(1).normal(0, 0.01, len(output)),
            "lost samples": np.r_[output[:middle], output[middle + fs // 50:]],
            "nonfinite": np.r_[output, np.nan],
        }.items():
            with self.subTest(name=name), self.assertRaises(RuntimeError):
                mobile_sync.align(recording, fs, playback, fs)

    def test_equally_strong_reflection_does_not_mimic_drift(self):
        playback = dsp.exponential_sweep(self.rate, 20, 20000, 2, 0.4)
        output = mobile_sync.wrap(playback, self.rate)[:, 0]
        # 首标记的反射稍强，末标记的直达声稍强。两只时钟完全相同。
        echo = np.roll(output, 61)
        rec = output + echo * np.linspace(1.01, 0.99, len(output))
        aligned = mobile_sync.align(rec, self.rate, playback, self.rate)
        np.testing.assert_array_equal(aligned, rec[round(.65 * self.rate) + 61:][:len(playback)].astype(np.float32))

    def test_invalid_playback_is_rejected(self):
        for playback in (np.zeros(20), np.zeros((1, 2, 3)), np.array([np.inf])):
            with self.assertRaises(ValueError):
                mobile_sync.wrap(playback, self.rate)
        with self.assertRaises(ValueError):
            mobile_sync.wrap(np.ones(1000), 8000)
