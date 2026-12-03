"""用已知频响与立体声信号验证保守校正，测试不代表真实主观听感评价。"""
import os
import sys
import unittest
from unittest.mock import patch
import numpy as np

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from room_eq import audio, dsp, tuning
from room_eq.workers import MeasurementWorker, PlayWorker
import sounddevice as sd


class TestStereoAlignment(unittest.TestCase):
    def test_shared_capture_measures_relative_delay_and_rejects_inconsistent_probes(self):
        fs = 48000
        signal, spacing, tail = audio.timing_signal(fs)
        rng = np.random.default_rng(2)
        for shift in (35, -48):
            recording = rng.normal(0, .0001, 4 * spacing + tail)
            for index, channel in enumerate(audio.TIMING_CHANNELS):
                # Common clock drift cancels across the repeated pairs.
                start = index * spacing + 1300 + index + shift * channel
                recording[start:start + len(signal)] += signal * (.02 if channel else .03)
            self.assertAlmostEqual(audio.stereo_arrival_difference(recording, fs), shift * 1000 / fs, delta=.02)
            recording[spacing:2*spacing] = 0
            self.assertIsNone(audio.stereo_arrival_difference(recording, fs))

    def test_full_audition_applies_delay_trim_and_polarity(self):
        fs = 48000
        data = np.zeros((4800, 2))
        data[50] = 1
        pair = dsp.prepare_audition_pair(
            data, fs, fs, include_room=True, delay_ms=(.75, 0), trim_db=(-6, 0), polarity=(-1, 1),
        )
        self.assertEqual(tuple(np.argmax(np.abs(pair[False]), axis=0)), (50, 50))
        self.assertEqual(tuple(np.argmax(np.abs(pair[True]), axis=0)), (86, 50))
        self.assertAlmostEqual(pair[True][86, 0] / pair[True][50, 1], -10 ** (-6/20), places=6)
        self.assertIn(86, np.flatnonzero(pair[True][:, 0]))
        self.assertEqual(np.count_nonzero(pair[True][:, 0]), 1)


class TestSpatialTuning(unittest.TestCase):
    def setUp(self):
        self.f = np.geomspace(20, 20000, 2048)

    def test_spatial_correction_keeps_shared_peak_and_rejects_one_position_peak(self):
        f = self.f
        shared = 8 * np.exp(-0.5 * (np.log2(f / 110) / 0.20) ** 2)
        local = 12 * np.exp(-0.5 * (np.log2(f / 240) / 0.13) ** 2)
        _, common_peak, _ = dsp.spatial_room_response([shared, shared + local, shared])
        target = dsp.room_target_db(f, common_peak, 0, 0, 40)
        corr = dsp.listening_correction(f, common_peak, target, strength=0.9)
        self.assertLess(np.interp(110, f, corr), -3)
        self.assertAlmostEqual(np.interp(240, f, corr), 0, delta=0.1)

    def test_room_gain_preserves_broad_bass_lift(self):
        f = self.f
        shelf = 4 / (1 + (f / 180) ** 2)
        target = dsp.room_target_db(f, shelf, 0, 0, 40)
        self.assertGreater(np.interp(90, f, target), 1.8)
        before = dsp.listening_correction(f, shelf, np.zeros_like(f), strength=0.9)
        after = dsp.listening_correction(f, shelf, target, strength=0.9)
        self.assertGreater(np.interp(90, f, after) - np.interp(90, f, before), 1.3)

    def test_bass_offset_adds_to_the_measured_baseline(self):
        f = self.f
        shelf = 3 / (1 + (f / 180) ** 2)
        low = dsp.room_target_db(f, shelf, -0.5, 0, 40, treble_start_hz=3000)
        high = dsp.room_target_db(f, shelf, -0.5, 1.5, 40, treble_start_hz=3000)
        expected = dsp.target_curve_db(f, 0, 1.5)
        np.testing.assert_allclose(high - low, expected, atol=1e-12)
        self.assertGreater(np.interp(80, f, high - low), 1)

    def test_tone_controls_change_wide_bands_and_protect_low_extension(self):
        f = np.array([20, 40, 80, 160, 1150, 2300, 4600, 10000, 20000])
        presence = dsp.tone_adjustment_db(f, 0, 3.5, 0, 80, 20000)
        self.assertGreater(presence[4], 1.5)
        self.assertGreater(presence[5], 3)
        self.assertGreater(presence[6], 1.5)
        bass = dsp.tone_adjustment_db(f, 3, 0, 0, 80, 20000)
        np.testing.assert_array_equal(bass[:3], 0)
        self.assertGreater(bass[3], 1)
        self.assertEqual(bass[-1], 0)

    def test_verification_compares_eq_shape_and_ignores_constant_offset(self):
        expected = np.r_[np.zeros(50), np.full(12, 3.5), np.zeros(50)]
        self.assertIn("预期相符", dsp.describe_verification(expected, expected - 4))
        self.assertIn("明显小于预期", dsp.describe_verification(expected, np.ones_like(expected) * -4))
        self.assertIn("不吻合", dsp.describe_verification(expected, -expected))

    def test_verification_with_common_reference_detects_a_bypassed_gain(self):
        expected = np.full(60, -3.0)
        self.assertIn("预期相符", dsp.describe_verification(expected, expected, shared_reference=True))
        self.assertIn("明显小于预期", dsp.describe_verification(expected, np.zeros(60), shared_reference=True))

    def test_decay_windows_preserve_impulse_timing_and_track_a_damped_mode(self):
        fs = 16000
        origin = 80
        time = np.arange(fs) / fs
        frequency = np.array([100.0])
        delays = [0, 50, 150, 250]
        mode = np.pad(np.cos(2 * np.pi * 100 * time) * np.exp(-time / 0.15), (origin, 0))
        decay = dsp.spectral_decay(mode, fs, origin, frequency, delays).ravel()
        np.testing.assert_allclose(np.diff(decay[1:]), -20 * 0.1 / (0.15 * np.log(10)), atol=0.03)
        impulse = np.zeros_like(mode)
        impulse[origin] = 1
        decay = dsp.spectral_decay(impulse, fs, origin, frequency, delays).ravel()
        self.assertAlmostEqual(decay[0], 0)
        self.assertLess(decay[1:].max(), -80)

    def test_predicted_impulse_matches_the_selected_channel_peq(self):
        fs = 48000
        samples = np.zeros(fs)
        samples[240] = 1
        filt = tuning.PeakFilter(110, -4, 2, "L")
        eq = {"filters": [filt], "gains": np.zeros(2), "balance_db": (0, 0)}
        left = tuning.predict_impulse(samples, eq, fs, "L")
        right = tuning.predict_impulse(samples, eq, fs, "R")
        np.testing.assert_array_equal(right, samples)
        measured = 20 * np.log10(abs(np.fft.rfft(left)[110]))
        self.assertAlmostEqual(measured, -4, places=6)
        self.assertTrue((left[:240] == 0).all())


class TestStereoMeasurement(unittest.TestCase):
    def test_sweep_noise_gate_distinguishes_quiet_and_noisy_bands(self):
        fs = 48000
        lead = int(fs * 0.75)
        sweep = dsp.exponential_sweep(fs, 20, 20000, duration=5)
        time = np.arange(lead + len(sweep)) / fs
        noise = 0.06 * np.sin(2 * np.pi * 160 * time)
        noise += 0.0005 * np.random.default_rng(42).normal(size=len(noise))
        recording = np.pad(sweep, (lead, 0)) * 0.2 + noise
        centers, snr = dsp.sweep_snr(recording, fs, lead, len(sweep))
        self.assertLess(np.interp(160, centers, snr), 14)
        self.assertGreater(np.interp(1000, centers, snr), 25)

    def test_separate_sweeps_keep_sample_rate_and_check_both_input_levels(self):
        fs = 16000
        sweep = dsp.exponential_sweep(fs, 40, 5000, duration=0.3)
        params = {"f0": 40, "f1": 5000, "duration": 8, "stereo": True, "extra_point": True, "point_index": 2}
        worker = MeasurementWorker(1, 2, params)
        results, errors, calls = [], [], []
        worker.result_ready.connect(results.append)
        worker.error.connect(errors.append)
        reported_channels = []
        worker.sweep_started.connect(lambda index, total: reported_channels.append((index, total)))

        def measure(_out, _inp, settings, **kwargs):
            calls.append(dict(settings))
            if settings["duration"] == 1.5:
                return self.level_recording(settings, fs, level=0.005)
            level = 0.4 if settings["channel"] == 0 else 0.001
            return fs, level * np.pad(sweep, (40, fs * 2)), sweep

        with patch.object(audio.sd, "query_devices", return_value={"max_output_channels": 2}), \
             patch.object(audio, "measure", side_effect=measure):
            worker.run()
        self.assertEqual(errors, [])
        self.assertEqual([(call["duration"], call["channel"]) for call in calls],
                         [(1.5, 0), (1.5, 1), (8, 0), (8, 1)])
        self.assertEqual(reported_channels, [(0, 2), (1, 2)])
        self.assertTrue(all(call["samplerate"] == fs for call in calls[1:]))
        self.assertEqual(results[0]["channels"], 2)
        self.assertEqual(len(results[0]["impulses"]), 2)
        self.assertTrue(np.isfinite(results[0]["capture_reference_db"]))
        self.assertLess(results[0]["clip"], 0.02)
        self.assertTrue(results[0]["extra_point"])
        self.assertEqual(results[0]["point_index"], 2)

    @staticmethod
    def level_recording(settings, fs, level, noise_rms=1e-6):
        sweep = dsp.exponential_sweep(fs, settings["f0"], settings["f1"], settings["duration"])
        delay = round(0.11 * fs)
        lead = round(settings["noise_preroll"] * fs)
        tail = round(settings["tail"] * fs)
        rec = np.pad(sweep * level, (lead + delay, tail - delay))
        rec += np.random.default_rng(17).normal(0, noise_rms, len(rec))
        return fs, rec, sweep

    def test_level_check_stops_before_formal_sweep_on_bad_channel(self):
        for gain, noise, expected in ((0, 0, "weak"), (2, 1e-6, "clipped"), (0, 0.025, "noisy")):
            with self.subTest(expected=expected):
                params = {"f0": 40, "f1": 5000, "duration": 8, "stereo": True}
                worker = MeasurementWorker(1, 2, params)
                checks, results, errors = [], [], []
                worker.level_check_ready.connect(checks.append)
                worker.result_ready.connect(results.append)
                worker.error.connect(errors.append)

                def measure(_out, _inp, settings, **kwargs):
                    if settings["channel"] == 0:
                        return self.level_recording(settings, 16000, level=0.4)
                    return self.level_recording(settings, 16000, gain, noise)

                with patch.object(audio.sd, "query_devices", return_value={"max_output_channels": 2}), \
                     patch.object(audio, "measure", side_effect=measure) as record:
                    worker.run()
                self.assertEqual(errors, [])
                self.assertEqual(results, [])
                self.assertEqual(record.call_count, 2)
                self.assertFalse(checks[0]["passed"])
                self.assertEqual([reading["issue"] for reading in checks[0]["readings"]], ["", expected])

    def test_standalone_level_check_accepts_quiet_clean_audio_without_sweeping(self):
        params = {"f0": 40, "f1": 5000, "check_only": True, "duration": 8}
        worker = MeasurementWorker(1, 2, params)
        checks, results = [], []
        worker.level_check_ready.connect(checks.append)
        worker.result_ready.connect(results.append)
        with patch.object(audio.sd, "query_devices", return_value={"max_output_channels": 2}), \
             patch.object(audio, "measure", side_effect=lambda _, __, settings, **kwargs:
                           self.level_recording(settings, 16000, 0.005)) as record:
            worker.run()
        self.assertTrue(checks[0]["passed"])
        self.assertLess(checks[0]["readings"][0]["peak"], audio.MIN_RECORDING_PEAK)
        self.assertEqual(record.call_count, 1)
        self.assertEqual(results, [])

    def test_reused_level_check_goes_directly_to_sweeps_but_collects_formal_snr(self):
        params = {"f0": 40, "f1": 5000, "duration": 3, "stereo": True, "skip_level_check": True,
                  "noise_preroll": 0.75, "tail": 1.5}
        worker = MeasurementWorker(1, 2, params)
        checks, results, errors = [], [], []
        worker.level_check_ready.connect(checks.append)
        worker.result_ready.connect(results.append)
        worker.error.connect(errors.append)

        def record(_out, _in, settings, **_kwargs):
            self.assertEqual(settings["duration"], 3)
            return self.level_recording(settings, 16000, 0.12)

        with patch.object(audio.sd, "query_devices", return_value={"max_output_channels": 2}), \
             patch.object(audio, "measure", side_effect=record) as measure:
            worker.run()
        self.assertEqual(checks, [])
        self.assertEqual(errors, [])
        self.assertEqual(measure.call_count, 2)
        self.assertIsNotNone(results[0]["snr"])


class TestListeningCorrection(unittest.TestCase):
    def setUp(self):
        self.f = np.geomspace(20, 20000, 2048)

    def test_reduces_bass_peak_without_boosting_null_or_touching_treble(self):
        f = self.f
        measured = 8 * np.exp(-0.5 * (np.log2(f / 125) / 0.18) ** 2)
        measured -= 15 * np.exp(-0.5 * (np.log2(f / 250) / 0.06) ** 2)
        measured += 10 * np.exp(-0.5 * (np.log2(f / 5000) / 0.1) ** 2)
        corr = dsp.listening_correction(f, measured, np.zeros_like(f))
        self.assertTrue(np.all(corr <= 0))
        self.assertGreaterEqual(corr.min(), -6)
        np.testing.assert_array_equal(corr[(f <= 40) | (f >= 500)], 0)
        self.assertLess(float(np.interp(125, f, corr)), -2)
        band = (f > 80) & (f < 180)
        self.assertLess(np.mean((measured[band] + corr[band]) ** 2), np.mean(measured[band] ** 2))

    def test_deep_null_remains_unboosted_when_user_allows_boost(self):
        measured = -2 * np.exp(-0.5 * (np.log2(self.f / 100) / 0.25) ** 2)
        measured -= 18 * np.exp(-0.5 * (np.log2(self.f / 200) / 0.015) ** 2)
        corr = dsp.listening_correction(self.f, measured, np.zeros_like(self.f), max_boost_db=3, strength=1)
        self.assertEqual(corr[np.argmin(np.abs(self.f - 200))], 0)
        self.assertGreater(float(np.interp(100, self.f, corr)), 0)
        self.assertLessEqual(corr.max(), 3)

    def test_small_errors_and_zero_strength_do_not_change_response(self):
        measured = 0.4 * np.sin(np.log2(self.f))
        np.testing.assert_array_equal(dsp.listening_correction(self.f, measured, np.zeros_like(self.f)), 0)
        np.testing.assert_array_equal(dsp.listening_correction(self.f, measured * 20, np.zeros_like(self.f), strength=0), 0)

    def test_strength_scales_moderate_correction(self):
        measured = 4 * np.exp(-0.5 * (np.log2(self.f / 150) / 0.3) ** 2)
        full = dsp.listening_correction(self.f, measured, np.zeros_like(self.f), strength=1)
        half = dsp.listening_correction(self.f, measured, np.zeros_like(self.f), strength=0.5)
        np.testing.assert_allclose(half, full * 0.5)

    def test_log_reference_is_not_biased_by_fft_sampling_density(self):
        levels = []
        for f in (np.linspace(20, 20000, 10000), np.geomspace(20, 20000, 10000)):
            db = 12 + 0.5 * np.log2(f / 1000)
            levels.append(np.interp(1000, f, dsp.normalize_log_db(f, db)))
        self.assertLess(abs(levels[0] - levels[1]), 0.01)


class TestCalibration(unittest.TestCase):
    def test_microphone_response_is_removed_before_room_correction(self):
        calibration = dsp.parse_mic_calibration('"Sens Factor = -12"\n# Hz dB phase\n20 3 0\n100 1 0\n1000 0 0\n20000 -2 0')
        observed = calibration["db"] + 4
        corrected = dsp.apply_mic_calibration(calibration["f"], observed, calibration)
        np.testing.assert_allclose(corrected, 4)

    def test_invalid_calibration_is_rejected(self):
        for text in ("20 1\n20 2", "20 1\n100 nan", "0 1\n100 2", "not a calibration"):
            with self.subTest(text=text), self.assertRaises(ValueError):
                dsp.parse_mic_calibration(text)


class TestAudition(unittest.TestCase):
    def test_resampling_keeps_nyquist_tone_level_and_removes_aliases(self):
        x = (-1.0) ** np.arange(16)
        up = dsp.resample_fft(x, 16000, 32000)
        np.testing.assert_allclose(up, np.cos(np.pi * np.arange(32) / 2), atol=1e-6)
        down = dsp.resample_fft(np.cos(2 * np.pi * 4 * np.arange(16) / 16), 16000, 8000)
        np.testing.assert_allclose(down, (-1.0) ** np.arange(8), atol=1e-6)
        t = np.arange(48000) / 48000
        rejected = dsp.resample_fft(np.sin(2 * np.pi * 12000 * t), 48000, 16000)
        self.assertLess(float(np.max(np.abs(rejected))), 1e-5)

    def test_pair_retains_stereo_matches_rms_and_shares_peak_headroom(self):
        rng = np.random.default_rng(12)
        x = rng.standard_normal((12000, 2)) * 0.1
        x[100, 0] = 8  # 强瞬态，验证不会对 A/B 分别限峰而造成音量偏差。
        h = np.array([0.2, 0.6, 0.2])
        pair = dsp.prepare_audition_pair(x, 48000, 44100, h)
        a, b = pair[False], pair[True]
        self.assertEqual(a.shape, (11025, 2))
        self.assertEqual(a.shape, b.shape)
        self.assertFalse(np.allclose(a[:, 0], a[:, 1]))
        self.assertAlmostEqual(float(np.sqrt(np.mean(a * a))), float(np.sqrt(np.mean(b * b))), places=6)
        self.assertLessEqual(max(np.abs(a).max(), np.abs(b).max()), 0.950001)

    def test_flat_eq_pair_is_sample_aligned(self):
        x = np.random.default_rng(3).standard_normal((4000, 2)) * 0.1
        h = dsp.fir_from_response(np.array([20, 20000]), np.array([0, 0]), 48000, ntaps=513)
        pair = dsp.prepare_audition_pair(x, 48000, 48000, h)
        np.testing.assert_allclose(pair[False], pair[True], atol=1e-6)

    def test_preview_filter_matches_conservative_bass_curve(self):
        f = np.geomspace(20, 20000, 3000)
        measured = 8 * np.exp(-0.5 * (np.log2(f / 125) / 0.22) ** 2)
        corr = dsp.listening_correction(f, measured, np.zeros_like(f))
        h = dsp.fir_from_response(f, corr, 48000, ntaps=8193)
        actual = 20 * np.log10(np.abs(np.fft.rfft(h, 65536)) + 1e-12)
        frequencies = np.fft.rfftfreq(65536, 1 / 48000)
        for frequency in (80, 125, 200, 500, 1000, 5000):
            self.assertLess(abs(np.interp(frequency, frequencies, actual) - np.interp(frequency, f, corr)), 0.6)

    def test_playback_switch_preserves_position_and_crossfades_stereo(self):
        a = np.tile([0.1, -0.1], (100, 1))
        b = a * 2
        worker = PlayWorker(a, 1000)
        worker._callback(np.empty((7, 2)), 7, None, None)
        self.assertTrue(worker.switch_data(b))
        self.assertEqual(worker.position(), 7)
        output = np.empty((10, 2))
        worker._callback(output, 10, None, None)
        self.assertEqual(worker.position(), 17)
        self.assertGreater(output[0, 0], 0.1)
        self.assertLess(output[-1, 0], 0.2)
        np.testing.assert_allclose(output[:, 0], -output[:, 1])

    def test_short_loop_fills_entire_callback_without_gaps(self):
        x = np.array([[0.1, -0.1], [0.2, -0.2], [0.3, -0.3]])
        worker = PlayWorker(x, 1000, loop=True)
        output = np.empty((8, 2))
        worker._callback(output, 8, None, None)
        np.testing.assert_allclose(output, x[np.arange(8) % 3])
        self.assertEqual(worker.position(), 2)

    def test_stereo_gain_changes_keep_playing_and_transition_smoothly(self):
        source = np.full((30, 2), 0.25)
        worker = PlayWorker(source, 1000)
        worker.set_position_effect((0.25, 1.0), 0)
        output = np.empty((8, 2))
        worker._callback(output, 8, None, None)
        self.assertEqual(worker.position(), 8)
        self.assertGreater(output[0, 0], 0.0625)
        self.assertAlmostEqual(output[-1, 0], 0.0625)
        np.testing.assert_allclose(output[:, 1], 0.25)
        worker.switch_data(source, (1.0, 1.0))
        worker._callback(output, 8, None, None)
        self.assertEqual(worker.position(), 16)
        np.testing.assert_allclose(output[-1], [0.25, 0.25])

    def test_elevation_preview_matches_exported_filters_and_leaves_bass_intact(self):
        fs = 48000
        block = 4800
        t = np.arange(4 * block) / fs
        mono = 0.1 * (np.sin(2 * np.pi * 80 * t) + np.sin(2 * np.pi * 6200 * t)
                      + np.sin(2 * np.pi * 10500 * t))
        source = np.column_stack((mono, mono))
        worker = PlayWorker(source, fs)
        output = np.empty((block, 2), dtype=np.float32)
        for start, direction in ((0, 100), (block, -100)):
            worker.set_position_effect((1.0, 1.0), direction)
            worker._callback(output, block, None, None)
            self.assertEqual(worker.position(), start + block)
            bands = tuning.elevation_filters(direction)
            config = "\n".join(tuning.apo_filter_lines(bands))
            expected = tuning.filter_audio(source, tuning.parse_filters(config), fs)
            np.testing.assert_allclose(output[960:], expected[start + 960:start + block], atol=1e-7)
            self.assertLess(abs(tuning.combined_response(np.array([80.0]), bands, fs)[0]), 0.01)
        self.assertTrue(worker.switch_data(source, (1.0, 1.0)))
        worker._callback(output, block, None, None)
        np.testing.assert_allclose(output[960:], source[2 * block + 960:3 * block], atol=1e-7)
        self.assertGreater(abs(tuning.combined_response(np.array([6200.0]), tuning.elevation_filters(100), fs)[0]
                               - tuning.combined_response(np.array([6200.0]), tuning.elevation_filters(-100), fs)[0]), 3)

    def test_stopped_callback_outputs_silence(self):
        worker = PlayWorker(np.ones((20, 2)), 1000)
        worker.stop()
        output = np.ones((8, 2))
        with self.assertRaises(sd.CallbackStop):
            worker._callback(output, 8, None, None)
        np.testing.assert_array_equal(output, 0)
