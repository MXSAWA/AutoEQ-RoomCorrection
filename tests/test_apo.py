"""Equalizer APO 配置块（开/关）单元测试，不依赖真实安装。"""

from __future__ import annotations

import os
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from room_eq import apo  # noqa: E402


class TestConfigBlock(unittest.TestCase):
    def test_delay_and_polarity_survive_system_bypass_round_trip(self):
        from room_eq import tuning

        text = "\n".join(("Channel: all", tuning.balance_apo_line((-3, 0), (-1, 1)),
                          *tuning.delay_apo_lines((.71, 0))))
        with tempfile.TemporaryDirectory() as directory:
            file = os.path.join(directory, "config.txt")
            for enabled in (True, False, True):
                with open(file, "w", encoding="utf-8") as handle:
                    handle.write(apo.build_block(text, 0, enabled))
                state = apo.read_state(file)
                self.assertEqual(state["enabled"], enabled)
                self.assertEqual(state["eq"]["text"], text)
                self.assertEqual(tuning.parse_delay_ms(state["eq"]["text"]), (.71, 0))
                self.assertEqual(tuning.parse_polarity(state["eq"]["text"]), (-1, 1))
                self.assertEqual(tuning.parse_balance_db(state["eq"]["text"]), (-3, 0))

    def test_stereo_balance_survives_system_bypass_round_trip(self):
        from room_eq import tuning

        balance = tuning.stereo_balance_db(-50)
        text = "Channel: all\n" + tuning.balance_apo_line(balance)
        with tempfile.TemporaryDirectory() as directory:
            file = os.path.join(directory, "config.txt")
            for enabled in (True, False, True):
                with open(file, "w", encoding="utf-8") as handle:
                    handle.write(apo.build_block(text, 0, enabled))
                state = apo.read_state(file)
                self.assertEqual(state["enabled"], enabled)
                self.assertEqual(state["eq"]["text"], text)
                self.assertEqual(tuning.parse_balance_db(state["eq"]["text"]), (0, -6))

    def test_channel_selection_survives_system_bypass_round_trip(self):
        from room_eq import tuning

        filters = [tuning.PeakFilter(110, -4, 3, "L"), tuning.PeakFilter(165, 1, 2, "R")]
        graphic = "GraphicEQ: 20 0; 20000 -1"
        text = "\n".join(tuning.apo_filter_lines(filters, graphic))
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "config.txt")
            for enabled in (True, False, True):
                block = apo.build_block(text, -1, enabled)
                prefix = "" if enabled else "#"
                self.assertIn(f'{prefix}If: stage == "post-mix"\n{prefix}Channel: all', block)
                self.assertIn(f"\n{prefix}EndIf:\n", block)
                self.assertIn(f"{prefix}Channel: all\n{prefix}Preamp:", block)
                with open(path, "w", encoding="utf-8") as handle:
                    handle.write(block)
                state = apo.read_state(path)
                self.assertEqual(state["enabled"], enabled)
                self.assertEqual(state["eq"]["text"], text)
                self.assertEqual(tuning.parse_filters(state["eq"]["text"]), filters)

    def test_mixed_peq_and_tone_survive_disable_and_reload(self):
        from room_eq import tuning

        peq = tuning.PeakFilter(115.6, -3.5, 4)
        text = peq.apo_line() + "\nGraphicEQ: 20 0; 100 1; 20000 0"
        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "config.txt")
            for enabled in (True, False, True):
                block = apo.build_block(text, -1, enabled)
                with open(path, "w", encoding="utf-8") as fh:
                    fh.write(block)
                saved = apo.read_state(path)
                self.assertEqual(saved["enabled"], enabled)
                self.assertEqual(saved["eq"]["text"], text)
                self.assertEqual(tuning.parse_filters(saved["eq"]["text"]), [peq])
                if not enabled:
                    self.assertIn("\n#Filter: ON PK", block)
                    self.assertIn("\n#GraphicEQ:", block)

    def test_toggle_roundtrip_keeps_user_content(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "config.txt")
            with open(path, "w", encoding="utf-8") as fh:
                fh.write("# 用户自己的配置\nPreamp: -3 dB\n")

            graphic = "GraphicEQ: 20 -2; 1000 3; 20000 0"
            on_block = apo.build_block(graphic, -3.0, enabled=True)
            with open(path, encoding="utf-8") as fh:
                text = fh.read()
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(apo.replace_block(text, on_block))

            state = apo.read_state(path)
            self.assertTrue(state["applied"])
            self.assertTrue(state["enabled"])
            self.assertEqual(state["eq"], {"text": graphic, "preamp": -3.0})
            self.assertIn("\nPreamp: -3.0 dB", on_block)
            self.assertIn("GraphicEQ: 20 -2", on_block)

            off_block = apo.build_block(graphic, -3.0, enabled=False)
            with open(path, encoding="utf-8") as fh:
                text = fh.read()
            with open(path, "w", encoding="utf-8") as fh:
                fh.write(apo.replace_block(text, off_block))

            state = apo.read_state(path)
            self.assertTrue(state["applied"])
            self.assertFalse(state["enabled"])
            self.assertEqual(state["eq"], {"text": graphic, "preamp": -3.0})
            # 关闭时处理行必须被注释掉，否则 EQ 仍在生效
            for line in off_block.splitlines():
                if "GraphicEQ" in line or line.startswith("Preamp"):
                    self.assertTrue(line.startswith("#"), line)

            with open(path, encoding="utf-8") as fh:
                final = fh.read()
            self.assertIn("# 用户自己的配置", final)
            self.assertEqual(final.count("# RoomEQ state:"), 1)

    def test_replace_is_idempotent(self):
        text = "# base\n"
        block = apo.build_block("GraphicEQ: 20 0; 20000 0", 0.0, True)
        once = apo.replace_block(text, block)
        twice = apo.replace_block(once, block)
        self.assertEqual(once, twice)

    def test_export_correction_writes_standalone_file(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "sub", "RoomEQ_config.txt")
            apo.export_correction("GraphicEQ: 20 0; 1000 1", -1.5, path)
            with open(path, encoding="utf-8") as fh:
                text = fh.read()
            self.assertIn("RoomEQ state: ON", text)
            self.assertIn("Preamp: -1.5 dB", text)
            self.assertIn("GraphicEQ: 20 0", text)


class TestEndpointMatch(unittest.TestCase):
    """系统里存在同名端点时，必须精确区分，否则会误判 EQ 是否生效。"""

    ENDPOINTS = [
        {
            "guid": "A",
            "name": "扬声器",
            "driver": "Realtek(R) Audio",
            "display": "扬声器 (Realtek(R) Audio)",
            "state": 1,
            "eapo": True,
        },
        {
            "guid": "B",
            "name": "扬声器",
            "driver": "ME6S",
            "display": "扬声器 (ME6S)",
            "state": 1,
            "eapo": False,
        },
        {
            "guid": "C",
            "name": "耳机",
            "driver": "Realtek(R) Audio",
            "display": "耳机 (Realtek(R) Audio)",
            "state": 1,
            "eapo": False,
        },
    ]

    def test_duplicate_names_are_distinguished(self):
        ep = apo.match_endpoint("扬声器 (Realtek(R) Audio)", self.ENDPOINTS)
        self.assertIsNotNone(ep)
        self.assertEqual(ep["guid"], "A")
        self.assertTrue(ep["eapo"])

        ep2 = apo.match_endpoint("扬声器 (ME6S)", self.ENDPOINTS)
        self.assertEqual(ep2["guid"], "B")
        self.assertFalse(ep2["eapo"])

        ep3 = apo.match_endpoint("耳机 (Realtek(R) Audio)", self.ENDPOINTS)
        self.assertEqual(ep3["guid"], "C")
        self.assertFalse(ep3["eapo"])

    def test_unknown_device_returns_none(self):
        self.assertIsNone(apo.match_endpoint("不存在的设备 (X)", self.ENDPOINTS))

    def test_ambiguous_active_endpoint_does_not_claim_mount(self):
        name = self.ENDPOINTS[0]["display"]
        duplicate = dict(self.ENDPOINTS[0], guid="duplicate", eapo=False)
        self.assertIsNone(apo.match_endpoint(name, [*self.ENDPOINTS, duplicate]))
        self.assertEqual(apo.match_endpoint(name, [*self.ENDPOINTS, dict(duplicate, state=2)])["guid"], "A")


if __name__ == "__main__":
    unittest.main()
