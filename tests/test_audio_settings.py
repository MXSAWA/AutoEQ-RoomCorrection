"""测量前协商音箱与麦克风支持的采样率，不开启真实音频流。"""
import unittest
import os
import sys
from unittest.mock import patch
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from room_eq import audio


class TestAudioSettings(unittest.TestCase):
    def test_uses_microphone_rate_when_both_support_it(self):
        def check_input(**kwargs):
            if kwargs["samplerate"] != 44100:
                raise audio.sd.PortAudioError("Unsupported microphone sample rate")

        with patch.object(audio, "device_samplerate", side_effect=[48000, 44100]), \
             patch.object(audio.sd, "check_input_settings", side_effect=check_input), \
             patch.object(audio.sd, "check_output_settings") as output:
            self.assertEqual(audio.measurement_samplerate(10, 20), 44100)
            output.assert_called_once_with(device=10, channels=1, dtype="float32", samplerate=44100)

    def test_no_common_rate_suggests_compatible_mme(self):
        with patch.object(audio, "device_samplerate", return_value=48000), \
             patch.object(audio.sd, "check_input_settings", side_effect=audio.sd.PortAudioError("unsupported")), \
             patch.object(audio.sd, "InputStream") as stream:
            with self.assertRaisesRegex(RuntimeError, "兼容 MME"):
                audio.measurement_samplerate(10, 20)
            stream.assert_not_called()

    def test_explicit_sample_rate_is_not_silently_changed(self):
        with patch.object(audio.sd, "check_input_settings", side_effect=audio.sd.PortAudioError("unsupported")) as check:
            with self.assertRaises(RuntimeError):
                audio.measurement_samplerate(10, 20, requested=96000)
            self.assertEqual(check.call_count, 1)
