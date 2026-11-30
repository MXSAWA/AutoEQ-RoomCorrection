"""外部程序应使用自己的 Qt，不继承打包器的插件和 DLL 搜索路径。"""
import os
import base64
import json
import tempfile
import time
import unittest
from unittest.mock import call, patch

from room_eq import external


class TestExternalLaunch(unittest.TestCase):
    def test_clean_environment_keeps_system_and_neighbor_paths(self):
        environment = {
            "QT_PLUGIN_PATH": r"C:\Temp\_MEI123\PySide6\plugins",
            "QT_QPA_PLATFORM_PLUGIN_PATH": r"C:\Temp\_MEI123\platforms",
            "QT_QPA_PLATFORM": "offscreen", "QML2_IMPORT_PATH": "qml",
            "PATH": r"C:\Temp\_MEI123;C:\Temp\_MEI123\PySide6;C:\Temp\_MEI1234;C:\Windows\System32",
            "SystemRoot": r"C:\Windows",
        }
        clean = external.clean_environment(environment, r"C:\Temp\_MEI123")
        self.assertNotIn("QT_PLUGIN_PATH", clean)
        self.assertNotIn("QT_QPA_PLATFORM", clean)
        self.assertNotIn("QT_QPA_PLATFORM_PLUGIN_PATH", clean)
        self.assertNotIn("QML2_IMPORT_PATH", clean)
        self.assertEqual(clean["PATH"], r"C:\Temp\_MEI1234;C:\Windows\System32")
        self.assertEqual(clean["SystemRoot"], r"C:\Windows")
        self.assertIn("QT_PLUGIN_PATH", environment)

    def test_launch_is_clean_and_restores_parent_runtime(self):
        def shell(path, verb, parameters):
            self.assertNotIn("QT_PLUGIN_PATH", os.environ)
            self.assertNotIn("QT_QPA_PLATFORM", os.environ)
            self.assertEqual(os.environ["PATH"], r"C:\Windows\System32")
            self.assertEqual(path, "DeviceSelector.exe")
            return 42

        with patch.dict(os.environ, {"QT_PLUGIN_PATH": "parent-plugins", "QT_QPA_PLATFORM": "offscreen",
                                    "PATH": r"C:\Temp\_MEI123;C:\Windows\System32"}), \
             patch.object(external.sys, "_MEIPASS", r"C:\Temp\_MEI123", create=True), \
             patch.object(external, "_get_dll_directory", return_value="parent-dlls"), \
             patch.object(external, "_set_dll_directory") as set_dll, \
             patch.object(external, "_shell_execute", side_effect=shell):
            original = dict(os.environ)
            self.assertTrue(external.launch_external("DeviceSelector.exe"))
            self.assertEqual(dict(os.environ), original)
            self.assertEqual(set_dll.call_args_list, [call(None), call("parent-dlls")])

    def test_failed_launch_restores_runtime(self):
        with patch.dict(os.environ, {"QT_PLUGIN_PATH": "", "QML_IMPORT_PATH": "parent-qml"}), \
             patch.object(external, "_get_dll_directory", return_value="parent-dlls"), \
             patch.object(external, "_set_dll_directory") as set_dll, \
             patch.object(external, "_shell_execute", side_effect=OSError("launch failed")):
            original = dict(os.environ)
            self.assertFalse(external.launch_external("DeviceSelector.exe"))
            self.assertEqual(dict(os.environ), original)
            self.assertEqual(set_dll.call_args_list, [call(None), call("parent-dlls")])

    def test_shell_rejection_is_not_reported_as_success(self):
        with patch.object(external, "shell_execute", return_value=5):
            self.assertFalse(external.launch_external("DeviceSelector.exe"))

    @unittest.skipUnless(os.name == "nt", "Windows ShellExecute integration")
    def test_real_child_receives_clean_environment_and_dll_state_is_restored(self):
        old_dll = external._get_dll_directory()
        with tempfile.TemporaryDirectory() as directory:
            result_path = os.path.join(directory, "child.json")
            script = (
                "@{plugin=$env:QT_PLUGIN_PATH;platform=$env:QT_QPA_PLATFORM;path=$env:PATH} | "
                "ConvertTo-Json | Set-Content -Encoding UTF8 -LiteralPath '" + result_path.replace("'", "''") + "'"
            )
            encoded = base64.b64encode(script.encode("utf-16le")).decode("ascii")
            try:
                external._set_dll_directory(directory)
                with patch.dict(os.environ, {"QT_PLUGIN_PATH": "parent-plugins", "QT_QPA_PLATFORM": "offscreen",
                                            "PATH": directory + ";" + os.environ["PATH"]}), \
                     patch.object(external.sys, "_MEIPASS", directory, create=True):
                    original = dict(os.environ)
                    rc = external.shell_execute("powershell.exe", parameters="-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand " + encoded)
                    self.assertGreater(rc, 32)
                    self.assertEqual(dict(os.environ), original)
                    self.assertEqual(external._get_dll_directory(), directory)
                    deadline = time.monotonic() + 10
                    child = None
                    while time.monotonic() < deadline:
                        try:
                            with open(result_path, encoding="utf-8-sig") as fh:
                                child = json.load(fh)
                            break
                        except (OSError, ValueError):
                            time.sleep(0.05)
                    self.assertIsNotNone(child, "Child did not write its environment")
                    self.assertFalse(child["plugin"])
                    self.assertFalse(child["platform"])
                    self.assertNotIn(directory, child["path"])
            finally:
                external._set_dll_directory(old_dll)


if __name__ == "__main__":
    unittest.main()
