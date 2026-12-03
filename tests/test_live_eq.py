"""独立 EQ 配置更新与迁移回归测试；不修改系统配置或启动高权限进程。"""
import base64
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from room_eq import apo


class TestLiveEQ(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name) / "config.txt"
        self.root_text = "# My filters\nPreamp: -2 dB\n" + apo.integration_block()
        self.root.write_text(self.root_text, encoding="utf-8")
        self.eq = Path(apo.live_config_path(str(self.root)))
        self.eq.parent.mkdir()
        self.eq.write_text(apo.build_block("GraphicEQ: 20 0; 20000 0", 0, False), encoding="utf-8")
        self.find = patch.object(apo, "find_apo_config", return_value=str(self.root))
        self.find.start()
        self.addCleanup(self.find.stop)

    def test_apply_and_toggle_touch_only_independent_file(self):
        with patch.object(apo.subprocess, "run") as process, patch.object(apo, "_run_elevated") as elevated:
            for enabled in (True, False, True):
                result = apo.apply_correction("GraphicEQ: 20 -2; 20000 0", -1, enabled, reload=True)
                self.assertTrue(result["ok"], result)
                state = apo.read_state(str(self.root))
                self.assertEqual(state["enabled"], enabled)
                self.assertEqual(state["eq"]["preamp"], -1)
            process.assert_not_called()
            elevated.assert_not_called()
        self.assertEqual(self.root.read_text(encoding="utf-8"), self.root_text)

    def test_live_position_requires_the_same_enabled_configuration(self):
        expected = apo.read_state()["eq"]
        old = self.eq.read_bytes()
        self.assertFalse(apo.apply_correction("GraphicEQ: 20 0; 20000 0", 0, expected_eq=expected)["ok"])
        self.assertEqual(self.eq.read_bytes(), old)
        self.assertTrue(apo.apply_correction("GraphicEQ: 20 -1; 20000 0", 0)["ok"])
        old = self.eq.read_bytes()
        self.assertFalse(apo.apply_correction("GraphicEQ: 20 0; 20000 0", 0, expected_eq=expected)["ok"])
        self.assertEqual(self.eq.read_bytes(), old)

    def test_failed_replace_preserves_previous_eq(self):
        old = self.eq.read_bytes()
        with patch.object(apo.os, "replace", side_effect=PermissionError("busy")), patch.object(apo.time, "sleep"):
            result = apo.apply_correction("GraphicEQ: 20 -9; 20000 0", 0)
        self.assertFalse(result["ok"])
        self.assertEqual(self.eq.read_bytes(), old)
        self.assertEqual(list(self.eq.parent.glob("*.tmp")), [])

    def test_missing_include_requires_setup_without_writing_root(self):
        self.root.write_text("# unrelated config\n", encoding="utf-8")
        result = apo.apply_correction("GraphicEQ: 20 -9; 20000 0", 0)
        self.assertTrue(result["need_setup"])
        self.assertEqual(self.root.read_text(encoding="utf-8"), "# unrelated config\n")

    def test_migration_keeps_existing_filters_and_eq(self):
        original_eq = apo.build_block("GraphicEQ: 20 -3; 20000 1", -1, True)
        self.root.write_text("# keep me\n" + original_eq, encoding="utf-8")
        with patch.object(apo, "_user_sid", return_value="S-1-5-21-12345"), \
             patch.object(apo, "_run_elevated") as elevated, \
             patch.object(apo, "helper_ready", return_value=True):
            self.assertTrue(apo.setup_helper(str(self.root))["ok"])
        script = elevated.call_args.args[0]
        self.assertIn("$initial = $match.Value", script)
        self.assertIn(apo.integration_block(), script)
        self.assertNotIn("20000 1", script)
        self.assertNotIn("Restart-Service", script)
        self.assertNotIn("Register-ScheduledTask ", script)
        self.assertIn("Unregister-ScheduledTask", script)

    def test_replacing_block_preserves_literal_include_path(self):
        text = apo.replace_block(apo.build_block("GraphicEQ: 20 0", 0), apo.integration_block())
        self.assertTrue(apo.has_live_include(text))
        self.assertEqual(text, apo.replace_block(text, apo.integration_block()))

    def test_authorization_request_does_not_create_a_runnable_script(self):
        with patch.object(apo, "shell_execute", return_value=5) as launch, \
             patch.object(apo.tempfile, "gettempdir", return_value=self.directory.name):
            with self.assertRaisesRegex(RuntimeError, "管理员权限"):
                apo._run_elevated("# simulated setup")
        command = launch.call_args.args[2]
        body = base64.b64decode(command.split()[-1]).decode("utf-16-le")
        self.assertIn("# simulated setup", body)
        self.assertIn("-EncodedCommand", command)
        self.assertNotIn("-File", command)
        self.assertEqual(list(self.root.parent.glob("*.ps1")), [])

    @unittest.skipUnless(os.name == "nt", "Windows ACL migration")
    def test_migration_script_on_temporary_config(self):
        original_eq = apo.build_block("GraphicEQ: 20 -4; 20000 0", -2, True)
        self.root.write_text("# preserved\n" + original_eq, encoding="utf-8")

        def run_in_temp(script, timeout):
            # 仅对本测试临时目录执行配置/ACL操作，绝不操作真实计划任务。
            self.assertIn(f"$root = '{apo._q(str(self.root))}'", script)
            script = script.replace("Unregister-ScheduledTask -TaskName 'RoomEQ_Helper' -Confirm:$false -ErrorAction SilentlyContinue\n", "")
            result = subprocess.run(
                ["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", "$ErrorActionPreference = 'Stop'\n" + script],
                capture_output=True, text=True, timeout=20, creationflags=apo._NO_WINDOW,
            )
            self.assertEqual(result.returncode, 0, result.stderr)

        with patch.object(apo, "_run_elevated", side_effect=run_in_temp):
            result = apo.setup_helper(str(self.root))
        self.assertTrue(result["ok"], result)
        self.assertTrue(apo.helper_ready(str(self.root)))
        self.assertTrue(apo.read_state(str(self.root))["enabled"])
        self.assertIn("# preserved", self.root.read_text(encoding="utf-8"))
        self.assertTrue(Path(str(self.root) + ".roomeq.live.bak").exists())


if __name__ == "__main__":
    unittest.main()
