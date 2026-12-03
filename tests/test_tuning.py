import os
import sys
import unittest

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from room_eq import dsp, tuning


class TestParametricCalibration(unittest.TestCase):
    def test_layered_music_audition_matches_loudness_and_keeps_same_position(self):
        fs = 48000
        t = np.arange(fs) / fs
        signal = np.column_stack([0.3 * np.sin(2 * np.pi * 75 * t) + 0.2 * np.sin(2 * np.pi * 1900 * t)] * 2)
        filters = [tuning.PeakFilter(75, -6, 2)]
        variants = dsp.prepare_audition_pair(signal, fs, fs, h=np.array([0.5, 0, 0.5]), filters=filters,
                                             include_room=True, perceptual=True)
        self.assertEqual(set(variants), {False, "room", True})
        self.assertTrue(all(samples.shape == signal.shape for samples in variants.values()))
        powers = [dsp.programme_loudness_power(samples, fs) for samples in variants.values()]
        np.testing.assert_allclose(powers, powers[0], rtol=0.002)
        self.assertGreater(np.linalg.norm(variants[True] - variants["room"]), 0.1)

    def test_rejects_untrusted_frequency_bands(self):
        f = np.geomspace(20, 20000, 1600)
        peak = 11 * np.exp(-0.5 * (np.log2(f / 110) / 0.13) ** 2)
        target = np.zeros_like(peak)
        positions = [peak] * 3
        trust = (f < 90) | (f > 135)
        self.assertTrue(tuning.fit_room_filters(f, positions, target, 40, 300))
        self.assertEqual(tuning.fit_room_filters(f, positions, target, 40, 300, trusted=trust), [])

    def setUp(self):
        self.f = np.geomspace(20, 20000, 2000)

    def test_stable_peak_is_cut_without_chasing_one_position_or_filling_null(self):
        f = self.f
        shared = 8 * np.exp(-0.5 * (np.log2(f / 95) / 0.16) ** 2)
        shared -= 13 * np.exp(-0.5 * (np.log2(f / 167) / 0.07) ** 2)
        local = 14 * np.exp(-0.5 * (np.log2(f / 226) / 0.1) ** 2)
        positions = [shared, shared + local, shared]
        target = np.zeros_like(f)
        self.assertEqual(tuning.fit_room_filters(f, positions[:2], target, 40, 300), [])
        bands = tuning.fit_room_filters(f, positions, target, 40, 300)
        self.assertEqual(len(bands), 1)
        self.assertAlmostEqual(bands[0].frequency, 95, delta=3)
        self.assertTrue(0 > bands[0].gain >= -5)
        eq = tuning.combined_response(f, bands, 48000)
        self.assertLess(np.interp(95, f, eq), -3)
        self.assertGreater(np.interp(167, f, eq), -1)
        self.assertGreater(np.interp(226, f, eq), -1)
        self.assertLessEqual(float(eq.max()), 1e-6)

    def test_uniform_bass_weight_does_not_create_fake_peak_filters(self):
        shelf = 6 / (1 + (self.f / 200) ** 2)
        self.assertEqual(tuning.fit_room_filters(self.f, [shelf] * 3, np.zeros_like(self.f), 40, 300), [])

    def test_auto_tune_adapts_to_bass_extension_without_cutting_a_broad_treble_contour(self):
        f = self.f
        natural = dsp.target_curve_db(f, -0.7, 4)
        bright = natural - 25 / (1 + (f / 110) ** 8) + 8 / (1 + (6000 / f) ** 6)
        normal = tuning.plan_auto_tune(f, [natural], 20, 20000, 48000)
        extended = tuning.plan_auto_tune(f, [bright] * 3, 20, 20000, 48000, calibrated=True)
        restricted = tuning.plan_auto_tune(f, [bright], 20, 4000, 48000)
        self.assertGreater(extended.low_hz, normal.low_hz + 40)
        self.assertEqual(normal.bass, 1.5)
        self.assertLess(extended.bass, normal.bass)
        self.assertEqual(tuning.plan_auto_tune(f, [natural], 150, 20000, 48000).bass, 0)
        self.assertLessEqual(restricted.tone_high_hz, 4000)
        self.assertEqual((normal.tilt, normal.treble_start_hz, normal.bass_fc), (-0.5, 3000, 150))

    def test_full_range_filters_correct_multiple_bands_and_can_target_one_speaker(self):
        f = self.f
        target = dsp.target_curve_db(f, -0.5, 1.5, treble_start_hz=3000)

        def bell(center, gain, spread):
            return gain * np.exp(-0.5 * (np.log2(f / center) / spread) ** 2)

        left = bell(780, 4.2, 0.37) + bell(4200, 3.3, 0.2) + bell(12000, 4.4, 0.27)
        right = bell(780, 3.6, 0.37) - bell(1750, 3.2, 0.38) + bell(12000, 3.8, 0.27)
        pairs = [(target + left * scale, target + right * scale) for scale in (1, 0.9, 1.08)]
        positions = [dsp.mean_power_db(pair) for pair in pairs]
        channel_checks = [response for pair in pairs for response in pair]
        args = (f, positions, target, 350, 20000, 48000)
        filters = tuning.fit_spectral_filters(*args, True, channel_checks)
        self.assertTrue(any(p.frequency < 1000 and p.q <= 1.65 for p in filters))
        self.assertTrue(any(1450 < p.frequency < 2200 and p.gain > 0 and p.channel == "R" for p in filters))
        self.assertTrue(any(3500 < p.frequency < 5000 and p.channel == "L" for p in filters))
        self.assertTrue(any(p.frequency > 10000 for p in filters))
        for channel, response in (("L", left), ("R", right)):
            corrected = response + tuning.combined_response(f, filters, 48000, channel)
            band = f >= 350
            self.assertLess(np.linalg.norm(corrected[band]), 0.6 * np.linalg.norm(response[band]))
        limited = tuning.fit_spectral_filters(*args, False, channel_checks)
        self.assertTrue(limited)
        self.assertTrue(all(-1 <= p.gain < 0 for p in limited))
        restricted = tuning.fit_spectral_filters(*args, True, channel_checks, trusted=f < 7000)
        self.assertTrue(restricted)
        self.assertTrue(all(p.frequency < 7000 for p in restricted))

    def test_single_point_full_range_fits_peaks_and_dips_without_calibration(self):
        f = self.f
        target = np.zeros_like(f)

        def bell(center, width):
            return np.exp(-0.5 * (np.log2(f / center) / width) ** 2)

        error = -8 * bell(8800, 0.32) - 5 * bell(570, 0.21) + 9 * bell(4100, 0.22)
        filters = tuning.fit_spectral_filters(
            f, [error], target, 350, 20000, 48000, False, single_position=True, max_filters=12,
        )
        self.assertTrue(any(p.gain > 4 and 7500 <= p.frequency <= 10000 for p in filters))
        self.assertTrue(any(p.gain < -5 and 3200 <= p.frequency <= 5100 for p in filters))
        corrected = error + tuning.combined_response(f, filters, 48000)
        band = f >= 350
        self.assertLess(np.linalg.norm(corrected[band]), .4 * np.linalg.norm(error[band]))
        self.assertTrue(all(p.channel == "all" for p in filters))

        bass = -8 * bell(90, 0.25) + 10 * bell(200, 0.15)
        low_filters = tuning.fit_listening_position(
            f, [bass], target, 40, 350, 8, 48000, False, single_position=True,
        )
        low_eq = tuning.combined_response(np.array([90., 200.]), low_filters, 48000)
        self.assertGreater(low_eq[0], 3)
        self.assertLess(low_eq[1], -5)

    def test_single_point_fits_each_measured_channel_and_respects_available_band(self):
        f = self.f
        target = np.zeros_like(f)
        left = -9 * np.exp(-0.5 * (np.log2(f / 8800) / 0.30) ** 2)
        right = 8 * np.exp(-0.5 * (np.log2(f / 12000) / 0.24) ** 2)
        measured = [dsp.mean_power_db((left, right))]
        args = (f, measured, target, 350, 20000, 48000, False, (left, right))
        filters = tuning.fit_spectral_filters(*args, single_position=True)
        self.assertTrue(any(p.channel == "L" and p.gain > 3 for p in filters))
        self.assertTrue(any(p.channel == "R" and p.gain < -3 for p in filters))
        for name, error in (("L", left), ("R", right)):
            corrected = error + tuning.combined_response(f, filters, 48000, name)
            self.assertLess(np.linalg.norm(corrected), .55 * np.linalg.norm(error))
        restricted = tuning.fit_spectral_filters(*args, single_position=True, trusted=f < 6000)
        self.assertTrue(all(p.frequency < 6000 for p in restricted))

    def test_regional_filters_improve_each_seat_without_boosting_a_local_notch(self):
        f = self.f
        target = np.zeros_like(f)

        def bell(center, width):
            return np.exp(-0.5 * (np.log2(f / center) / width) ** 2)

        left = 8 * bell(115, 0.18) - 8 * bell(8800, 0.34)
        right = -6 * bell(170, 0.39) + 8 * bell(4100, 0.31)
        local_notch = 12 * bell(1600, 0.08)
        pairs = [(left * (1 + shift), right * (1 - shift)) for shift in (0, -0.13, 0.1)]
        pairs[0] = (left - local_notch, right)
        positions = [dsp.mean_power_db(pair) for pair in pairs]
        channels = [trace for pair in pairs for trace in pair]
        plan = tuning.plan_auto_tune(f, positions, 20, 20000, 48000, channel_checks=channels)
        self.assertEqual(plan.max_boost, 4)
        room = tuning.fit_listening_position(f, positions, target, 30, 350, plan.max_cut, 48000, False, channels,
                                             regional=True, max_filters=plan.max_filters)
        high = tuning.fit_spectral_filters(f, positions, target, 350, 20000, 48000, False, channels, regional=True,
                                           max_filters=tuning.REGION_SPECTRAL_FILTERS, base_filters=room)
        eq = np.stack([tuning.combined_response(f, room + high, 48000, channel) for channel in ("L", "R")])
        self.assertLess(np.interp(115, f, eq[0]), -5)
        self.assertGreater(np.interp(170, f, eq[1]), 3)
        self.assertGreater(np.interp(8800, f, eq[0]), 4)
        self.assertLess(np.interp(4100, f, eq[1]), -5)
        self.assertLess(abs(np.interp(1600, f, eq[0])), 0.8)
        self.assertTrue(all(-8 <= band.gain <= 4 for band in room))
        self.assertTrue(all(-9 <= band.gain <= 5 for band in high))
        before = np.sqrt(np.mean(np.square(pairs), axis=(1, 2)))
        after = np.sqrt(np.mean(np.square(np.array(pairs) + eq), axis=(1, 2)))
        self.assertTrue(np.all(after < before * 0.6))

    def test_repeatable_deep_treble_dip_gets_a_bounded_boost_on_the_affected_channel(self):
        f = self.f
        fs = 48000
        target = np.zeros_like(f)
        dip = -9 * np.exp(-0.5 * (np.log2(f / 8800) / 0.38) ** 2)
        pairs = [(dip * scale, target) for scale in (1, 0.9, 1.08)]
        positions = [dsp.mean_power_db(pair) for pair in pairs]
        channels = [curve for pair in pairs for curve in pair]
        filters = tuning.fit_spectral_filters(f, positions, target, 350, 20000, fs, True, channels)
        self.assertTrue(filters)
        self.assertTrue(all(p.channel == "L" and 0 < p.gain <= 1.5 and p.q <= 1.65 for p in filters))
        response = tuning.combined_response(f, filters, fs, "L")
        self.assertGreater(np.interp(8800, f, response), 1.2)
        np.testing.assert_array_equal(tuning.combined_response(f, filters, fs, "R"), target)
        preamp = tuning.required_preamp([20, 20000], [0, 0], filters, fs)
        self.assertLessEqual(response.max() + preamp, 1e-6)
        for filt in filters:
            np.testing.assert_array_less(np.abs(np.roots(filt.coefficients(fs)[3:])), 1)

    def test_treble_boost_skips_deep_narrow_dips_and_missing_evidence(self):
        f = self.f
        target = np.zeros_like(f)
        offset = np.log2(f / 8800)
        wide = -9 * np.exp(-0.5 * (offset / 0.38) ** 2)
        narrow = -14 * np.exp(-0.5 * (offset / 0.06) ** 2)
        for positions, calibrated, trusted in (
            ([narrow] * 3, True, None),
            ([wide + narrow] * 3, True, None),
            ([wide, wide, target], True, None),
            ([wide] * 3, False, None),
            ([wide] * 3, True, f < 6000),
        ):
            with self.subTest(calibrated=calibrated, limited_band=trusted is not None,
                              center_depths=tuple(np.interp(8800, f, p) for p in positions)):
                filters = tuning.fit_spectral_filters(f, positions, target, 350, 20000, 48000, calibrated,
                                                      trusted=trusted)
                self.assertFalse(any(p.gain > 0 for p in filters))

    def test_treble_broad_cut_uses_main_and_corroborating_seat(self):
        f = self.f
        clean = np.zeros_like(f)
        peak = 6 * np.exp(-0.5 * (np.log2(f / 9400) / 0.3) ** 2)
        args = (f, [peak, peak * 0.8, clean], clean, 350, 20000, 48000, True)
        bank = tuning.fit_spectral_filters(*args)
        self.assertTrue(any(p.frequency >= 5000 and p.gain < 0 for p in bank))
        unsupported = tuning.fit_spectral_filters(f, [peak, clean, clean], *args[2:])
        self.assertEqual(unsupported, [])

    def test_spectral_filters_skip_reflections_deep_null_and_out_of_range_peaks(self):
        f = self.f
        natural = np.zeros_like(f)
        narrow_null = -15 * np.exp(-0.5 * (np.log2(f / 2900) / 0.045) ** 2)
        reflected = 7 * np.exp(-0.5 * (np.log2(f / 4800) / 0.16) ** 2)
        upper = 6 * np.exp(-0.5 * (np.log2(f / 12500) / 0.2) ** 2)
        curves = [narrow_null + upper + reflected, narrow_null + upper, narrow_null + upper]
        filters = tuning.fit_spectral_filters(f, curves, natural, 350, 8500, 48000, True)
        self.assertEqual(filters, [])
        self.assertEqual(tuning.fit_spectral_filters(f, curves[:2], natural, 350, 20000, 48000, True), [])

    def test_unilateral_resonance_does_not_cut_the_other_side(self):
        f = self.f
        natural = dsp.target_curve_db(f, -0.7, 1)
        left = natural + 12 * np.exp(-0.5 * (np.log2(f / 110) / 0.135) ** 2)
        combined = dsp.mean_power_db([left, natural])
        bank = tuning.fit_auto_room_filters(f, [combined] * 3, natural, 40, 300, 5.5, 48000, False,
                                            [left, natural] * 3)
        self.assertTrue(bank)
        self.assertTrue(all(band.channel == "L" for band in bank))
        self.assertLess(tuning.combined_response(np.array([110]), bank, 48000, "L")[0], -2.5)
        self.assertEqual(tuning.combined_response(np.array([110]), bank, 48000, "R")[0], 0)
        shared = tuning.fit_auto_room_filters(f, [left] * 3, natural, 40, 300, 5.5, 48000, False, [left, left] * 3)
        self.assertIn("all", [band.channel for band in shared])

    def test_left_and_right_filters_use_independent_headroom_and_audition(self):
        fs = 48000
        filters = [tuning.PeakFilter(110, 5, 2, "L"), tuning.PeakFilter(110, 5, 2, "R")]
        self.assertAlmostEqual(tuning.required_preamp([20, 20000], [0, 0], filters, fs), -5)
        t = np.arange(fs) / fs
        src = 0.1 * np.sin(2 * np.pi * 110 * t)
        pair = dsp.prepare_audition_pair(src, fs, fs, filters=filters[:1], include_room=True, room_filters=[])
        self.assertEqual(set(pair), {False, True})
        self.assertEqual(pair[True].shape, (fs, 2))
        applied = pair[True]
        delta = 20 * np.log10(np.linalg.norm(applied[fs // 2:, 0]) / np.linalg.norm(applied[fs // 2:, 1]))
        self.assertAlmostEqual(delta, 5, places=2)

    def test_main_seat_fit_corrects_channels_at_their_own_frequencies(self):
        f = self.f
        fs = 48000
        left_peak = -tuning.PeakFilter(106.8, -6, 5.2).response(f, fs)
        right_peak = -tuning.PeakFilter(139.2, -5, 4.8).response(f, fs)
        left = [left_peak, left_peak * 0.4, np.zeros_like(f)]
        right = [right_peak, np.zeros_like(f), right_peak * 0.45]
        combined = [dsp.mean_power_db(pair) for pair in zip(left, right, strict=True)]
        filters = tuning.fit_listening_position(
            f, combined, np.zeros_like(f), 40, 300, 8, fs, False,
            [curve for pair in zip(left, right, strict=True) for curve in pair],
        )
        self.assertEqual({p.channel for p in filters}, {"L", "R"})
        mask = (f >= 40) & (f <= 300)
        for channel, original in zip(("L", "R"), (left_peak, right_peak), strict=True):
            corrected = original + tuning.combined_response(f, filters, fs, channel)
            self.assertLess(np.linalg.norm(corrected[mask]), 0.25 * np.linalg.norm(original[mask]))

    def test_main_seat_repeat_can_confirm_an_isolated_peak_but_not_a_null(self):
        f = self.f
        clean = np.zeros_like(f)
        peak = -tuning.PeakFilter(92.6, -7, 6.1).response(f, 48000)
        null = tuning.PeakFilter(172, -17, 8).response(f, 48000)
        readings = [peak + null, clean, clean]
        args = (f, readings, clean, 40, 300, 8, 48000, False)
        self.assertEqual(tuning.fit_listening_position(*args), [])
        filters = tuning.fit_listening_position(*args, repeated=True)
        self.assertEqual(len(filters), 1)
        filt = filters[0]
        self.assertAlmostEqual(filt.frequency, 92.6, delta=1)
        self.assertLess(filt.gain, -6)
        self.assertEqual(tuning.fit_listening_position(*args, repeated=True, trusted=f > 120), [])

    def test_auto_tune_prefers_supported_peak_and_leaves_broad_bass_in_place(self):
        f = self.f
        natural = dsp.target_curve_db(f, -0.7, 4)
        shared = 9 * np.exp(-0.5 * (np.log2(f / 100) / 0.15) ** 2)
        local = 12 * np.exp(-0.5 * (np.log2(f / 260) / 0.10) ** 2)
        points = [natural + shared, natural + shared + local, natural + shared]
        one = tuning.plan_auto_tune(f, points[:1], 20, 20000, 48000)
        three = tuning.plan_auto_tune(f, points, 20, 20000, 48000)
        self.assertEqual(one.room_strength, 0)
        self.assertGreater(three.room_strength, 0)
        _, supported, _ = dsp.spatial_room_response(points)
        target = dsp.room_target_db(f, supported, three.tilt, three.bass, three.low_hz)
        bands = tuning.fit_room_filters(f, points, target, three.low_hz, three.high_hz, three.max_cut)
        self.assertEqual(len(bands), 1)
        self.assertAlmostEqual(bands[0].frequency, 100, delta=4)
        applied = tuning.combined_response(f, bands, 48000) * three.room_strength / 100
        self.assertLess(np.interp(100, f, applied), -2)
        self.assertGreater(np.interp(55, f, applied), -1)
        self.assertGreater(np.interp(260, f, applied), -1)

    def test_auto_boost_requires_shared_broad_deficit_and_usable_extension(self):
        f = self.f
        natural = dsp.target_curve_db(f, -0.7, 3)
        broad = 4 * np.exp(-0.5 * (np.log2(f / 153) / 0.44) ** 2)
        narrow = 12 * np.exp(-0.5 * (np.log2(f / 153) / 0.09) ** 2)
        rolloff = 14 / (1 + (f / 150) ** 6)

        def fit(positions, channel_checks=(), calibrated=False):
            _, supported, _ = dsp.spatial_room_response(positions)
            plan = tuning.plan_auto_tune(f, positions, 20, 20000, 48000, calibrated, channel_checks)
            target = dsp.room_target_db(f, supported, plan.tilt, plan.bass, plan.low_hz)
            filters = tuning.fit_auto_room_filters(
                f, positions, target, plan.low_hz, plan.high_hz, plan.max_cut, 48000,
                calibrated, channel_checks,
            )
            return plan, [p for p in filters if p.gain > 0]

        points = [natural - broad, natural - broad * 0.95, natural - broad * 1.05]
        plan, boosts = fit(points)
        self.assertGreater(plan.room_strength, 0)
        self.assertEqual(len(boosts), 1)
        self.assertAlmostEqual(boosts[0].frequency, 153, delta=21)
        self.assertLessEqual(boosts[0].gain, 1.5)
        self.assertLessEqual(fit(points, calibrated=True)[1][0].gain, 2)
        for positions in ([natural] * 3, points[:2], [points[0], natural, natural],
                          [natural - narrow] * 3, [natural - rolloff] * 3):
            self.assertEqual(fit(positions)[1], [])
        self.assertEqual(fit(points, channel_checks=[natural])[1], [])

    def test_preamp_accounts_for_overlapping_peq_and_graphic_gain(self):
        centers = np.array([20, 145, 20000])
        gains = np.array([0, 1.2, 0])
        boost = tuning.PeakFilter(145, 1.5, 1.05)
        preamp = tuning.required_preamp(centers, gains, [boost], 48000)
        self.assertLessEqual(preamp, -2.7)
        self.assertGreaterEqual(preamp, -2.8)
        cut = tuning.PeakFilter(145, -1.5, 1.05)
        self.assertAlmostEqual(tuning.required_preamp(centers, gains, [cut], 48000), -0.8, delta=0.2)

    def test_native_peq_preview_matches_predicted_relative_gain(self):
        fs = 48000
        t = np.arange(fs * 2) / fs
        # Use a reference tone outside the cut to remove the A/B matching gain.
        audio = 0.04 * (np.sin(2 * np.pi * 120 * t) + np.sin(2 * np.pi * 1200 * t))
        audio = np.column_stack((audio, audio * 0.6))
        filt = tuning.PeakFilter(120, -4, 4)
        pair = dsp.prepare_audition_pair(audio, fs, fs, filters=[filt])
        a = np.abs(np.fft.rfft(pair[False][-fs:, 0]))
        b = np.abs(np.fft.rfft(pair[True][-fs:, 0]))
        measured = 20 * np.log10((b[120] / b[1200]) / (a[120] / a[1200]))
        expected = filt.response(np.array([120, 1200]), fs)
        self.assertAlmostEqual(measured, expected[0] - expected[1], delta=0.05)
        np.testing.assert_allclose(pair[True][:, 1], pair[True][:, 0] * 0.6, atol=1e-7)
