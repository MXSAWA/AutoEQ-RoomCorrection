"""设备名匹配测试：音频服务重启后设备编号变化时的重新定位依据。"""

from __future__ import annotations

import os
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from room_eq import audio  # noqa: E402


class TestDeviceChoices(unittest.TestCase):
    HOSTS = [{"name": "MME"}, {"name": "Windows DirectSound"}, {"name": "Windows WASAPI"}]

    def device(self, name, host, out=2, inp=0):
        return {"name": name, "hostapi": host, "max_output_channels": out, "max_input_channels": inp}

    def test_default_hides_other_interfaces_and_preserves_real_devices(self):
        devices = [self.device("Speakers", 0), self.device("Speakers", 1),
                   self.device("Speakers", 2), self.device("HDMI 1", 2), self.device("HDMI 2", 2),
                   self.device("Microphone", 0, 0, 1), self.device("Microphone", 2, 0, 1)]
        self.assertEqual([s["index"] for s in audio.device_choices(devices, self.HOSTS, "output")], [2, 3, 4])
        self.assertEqual([s["index"] for s in audio.device_choices(devices, self.HOSTS, "input")], [5, 6])
        self.assertEqual(len(audio.device_choices(devices, self.HOSTS, "output", True)), 5)

    def test_fallback_is_per_direction_and_preserves_same_host_endpoints(self):
        devices = [self.device("Speakers", 2), self.device("USB mic 1", 0, 0, 1),
                   self.device("USB mic 1", 1, 0, 1), self.device("USB mic 2", 1, 0, 1),
                   self.device("USB mic 1", 1, 0, 1)]
        choices = audio.device_choices(devices, self.HOSTS, "input")
        self.assertEqual([s["index"] for s in choices], [1, 3])

    def test_compact_input_preserves_mme_even_with_truncated_names(self):
        devices = [self.device("USB Microphone long model name", 0, 0, 1),
                   self.device("USB Microphone long model name (USB Audio)", 2, 0, 1),
                   self.device("Microsoft Sound Mapper - Input", 0, 0, 1)]
        self.assertEqual([s["index"] for s in audio.device_choices(devices, self.HOSTS, "input")], [0, 1])

    def test_removed_device_does_not_fall_back_to_reused_index(self):
        devices = [self.device("USB 2", 2)]
        with patch.object(audio.sd, "query_devices", return_value=devices), \
             patch.object(audio.sd, "query_hostapis", return_value=self.HOSTS):
            self.assertIsNone(audio.resolve_device({"name": "USB 1", "hostapi": "Windows WASAPI", "index": 0}, "output"))


class TestNormalizeName(unittest.TestCase):
    def test_numbering_is_ignored(self):
        a = audio.normalize_name("Speakers 1 (Realtek HD Audio output with SST)")
        b = audio.normalize_name("Speakers (Realtek HD Audio output with SST)")
        self.assertEqual(a, b)

    def test_case_and_punctuation_ignored(self):
        self.assertEqual(
            audio.normalize_name("扬声器 (Realtek(R) Audio)"),
            audio.normalize_name(" 扬声器（Realtek R Audio）"),
        )

    def test_different_devices_stay_different(self):
        self.assertNotEqual(
            audio.normalize_name("扬声器 (Realtek(R) Audio)"),
            audio.normalize_name("耳机 (Realtek(R) Audio)"),
        )


if __name__ == "__main__":
    unittest.main()
