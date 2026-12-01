import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError
from zipfile import ZipFile

from room_eq import updates


class Download(io.BytesIO):
    def __init__(self, data, url=""):
        super().__init__(data)
        self.url = url

    def geturl(self):
        return self.url


def make_portable(path, version, extra=None):
    with ZipFile(path, "w") as archive:
        archive.writestr("AutoEQ/AutoEQ.exe", b"new executable")
        archive.writestr("AutoEQ/_internal/runtime", b"new runtime")
        archive.writestr("AutoEQ/licenses/notice", b"new license")
        archive.writestr("AutoEQ/THIRD_PARTY_NOTICES.md", b"new notices")
        archive.writestr("AutoEQ/" + updates.MARKER, json.dumps({"kind": "portable", "version": version}))
        if extra:
            archive.writestr(extra, b"unexpected")


class TestOfficialUpdates(unittest.TestCase):
    def test_version_and_distribution_match(self):
        def asset(suffix):
            name = "AutoEQ-v1.14.10-Windows-x64-" + suffix
            return dict(name=name, browser_download_url=f"{updates.RELEASES_URL}/download/v1.14.10/{name}",
                        state="uploaded", size=1024, digest="sha256:" + "a" * 64)

        data = {"tag_name": "v1.14.10", "assets": [asset("Setup.exe"), asset("Portable.zip")]}
        self.assertTrue(updates.parse_latest(data, "1.14.9", "portable").asset.name.endswith("Portable.zip"))
        self.assertTrue(updates.parse_latest(data, "1.14.9", "setup").asset.name.endswith("Setup.exe"))
        self.assertIsNone(updates.parse_latest(data, "1.14.10", "portable"))
        self.assertIsNone(updates.parse_latest({**data, "prerelease": True}, "1.14.9", "portable"))
        data["assets"][0]["browser_download_url"] = "https://example.com/setup.exe"
        with self.assertRaises(updates.UpdateError):
            updates.parse_latest(data, "1.14.9", "setup")

    def test_rate_limited_api_falls_back_to_official_checksum(self):
        version = "1.14.1"
        name = f"AutoEQ-v{version}-Windows-x64-Setup.exe"
        responses = [
            HTTPError(updates.LATEST_URL, 403, "rate limited", {}, None),
            Download(b"", f"{updates.RELEASES_URL}/tag/v{version}"),
            Download(f"{'b' * 64}  {name}\n".encode("ascii")),
        ]
        with patch.object(updates, "_request", side_effect=responses):
            release = updates.check_latest("setup", "1.14.0")
        self.assertEqual(release.asset.sha256, "b" * 64)
        self.assertEqual(release.asset.name, name)

    def test_redirect_rejects_untrusted_host_and_unencrypted_downloads(self):
        for url in ("http://github.com/file", "https://github.com.example.org/file",
                    "https://github.com@untrusted.example.org/file"):
            with self.subTest(url=url), self.assertRaises(updates.UpdateError):
                updates._allowed_url(url)
        updates._allowed_url("https://release-assets.githubusercontent.com/verified")

    def test_rejects_windows_archive_path_attacks(self):
        for extra in ("AutoEQ/_internal/../../escape", "AutoEQ/_internal/stream:ads",
                      "AutoEQ/_internal/CON.txt", "AutoEQ/_internal/RUNTIME"):
            with self.subTest(extra=extra), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                package = root / "app.zip"
                make_portable(package, "1.14.1", extra)
                with self.assertRaises(updates.UpdateError):
                    updates.extract_portable(package, root / "stage", "1.14.1", lambda: False)
                self.assertFalse((root / "escape").exists())

    def test_validated_staging_preserves_active_files_and_cleans_failed_download(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            package = root / "input.zip"
            make_portable(package, "1.14.1")
            data = package.read_bytes()
            digest = hashlib.sha256(data).hexdigest()
            name = "AutoEQ-v1.14.1-Windows-x64-Portable.zip"
            target = root / "current"
            target.mkdir()
            (target / "AutoEQ.exe").write_bytes(b"old version")
            for checksum in ("0" * 64, digest):
                release = updates.Release("1.14.1", "", updates.Asset(name, "", len(data), checksum), None)
                with patch.object(updates, "update_cache", return_value=root / "cache"), \
                     patch.object(updates, "_request", return_value=Download(data)):
                    if checksum != digest:
                        with self.assertRaises(updates.UpdateError):
                            updates.stage_update(release, target, "portable", lambda: False, lambda *_: None)
                        self.assertEqual(list(target.iterdir()), [target / "AutoEQ.exe"])
                    else:
                        stage = updates.stage_update(release, target, "portable", lambda: False, lambda *_: None)
                        self.assertEqual((stage / "payload/AutoEQ.exe").read_bytes(), b"new executable")
                        self.assertTrue((stage / "plan.json").is_file())
                self.assertEqual((target / "AutoEQ.exe").read_bytes(), b"old version")


@unittest.skipUnless(os.name == "nt", "Windows update transaction")
class TestPortableHandoff(unittest.TestCase):
    def test_replace_and_rollback_keep_unmanaged_files(self):
        powershell = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
        for successful in (True, False):
            with self.subTest(successful=successful), tempfile.TemporaryDirectory() as directory:
                root = Path(directory) / "App With Spaces"
                stage = root / ".autoeq-update-test"
                stage.mkdir(parents=True)
                old = root / "AutoEQ.exe"
                old.write_bytes(b"old executable")
                (root / updates.MARKER).write_text('{"kind":"portable","version":"1.14.0"}', encoding="ascii")
                (root / "user-profile.txt").write_text("keep", encoding="ascii")
                package = stage / "app.zip"
                make_portable(package, "1.14.1")
                updates.extract_portable(package, stage / "payload", "1.14.1", lambda: False)
                shutil.copyfile(Path(updates.__file__).with_name("update_apply.ps1"), stage / "apply.ps1")
                log = Path(directory) / "update.log"
                (stage / "plan.json").write_text(json.dumps({
                    "root": str(root), "kind": "portable", "version": "1.14.1", "from_version": "1.14.0",
                    "package": "", "pid": 2147483647, "log": str(log),
                }), encoding="ascii")
                wrapper = Path(directory) / "probe.ps1"
                wrapper.write_text(r"""
param([string]$Handoff, [int]$Code)
function Start-Process {
    param($FilePath, $WorkingDirectory, $ArgumentList, $WindowStyle, [switch]$PassThru)
    if ($ArgumentList -eq '--selftest') {
        Set-Content -LiteralPath (Join-Path $env:TEMP 'roomeq_selftest.txt') 'OK; eq=True'
        return ([pscustomobject]@{ExitCode=$Code} | Add-Member ScriptMethod WaitForExit { return $true } -PassThru)
    }
    Write-Output $ArgumentList[0]
}
& $Handoff
""", encoding="ascii")
                env = {**os.environ, "PSModulePath": str(powershell.parent / "Modules")}
                completed = subprocess.run(
                    [str(powershell), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                     "-File", str(wrapper), str(stage / "apply.ps1"), str(0 if successful else 1)],
                    capture_output=True, text=True, env=env, timeout=20, creationflags=subprocess.CREATE_NO_WINDOW,
                )
                self.assertEqual(completed.returncode, 0, completed.stderr)
                result = "success" if successful else "failed"
                self.assertIn(f"--ota-result={result}", completed.stdout)
                self.assertIn(f"Result: {result}", log.read_text(encoding="utf-8-sig"))
                self.assertFalse(stage.exists())
                self.assertEqual(old.read_bytes(), b"new executable" if successful else b"old executable")
                self.assertEqual((root / "user-profile.txt").read_text(), "keep")

    def test_installer_handoff_checks_artifact_and_reports_installation(self):
        powershell = Path(os.environ["SystemRoot"]) / "System32/WindowsPowerShell/v1.0/powershell.exe"
        with tempfile.TemporaryDirectory() as directory:
            working = Path(directory)
            root = working / "Installed AutoEQ"
            stage = working / ".autoeq-update-setup"
            root.mkdir()
            stage.mkdir()
            (root / "AutoEQ.exe").touch()
            (root / updates.MARKER).write_text('{"kind":"setup","version":"1.14.0"}', encoding="ascii")
            package = stage / "AutoEQ-v1.14.1-Windows-x64-Setup.exe"
            package.write_bytes(b"verified installer")
            shutil.copyfile(Path(updates.__file__).with_name("update_apply.ps1"), stage / "apply.ps1")
            log = working / "update.log"
            (stage / "plan.json").write_text(json.dumps({
                "root": str(root), "kind": "setup", "version": "1.14.1", "from_version": "1.14.0",
                "package": package.name, "pid": 2147483647, "log": str(log),
                "sha256": hashlib.sha256(package.read_bytes()).hexdigest(),
            }), encoding="ascii")
            wrapper = working / "probe.ps1"
            wrapper.write_text(r"""
param([string]$Handoff, [string]$AppRoot)
function Start-Process {
    param($FilePath, $WorkingDirectory, $ArgumentList, [switch]$Wait, [switch]$PassThru)
    if ($FilePath -like '*-Setup.exe') {
        if ($ArgumentList -notcontains "/DIR=`"$AppRoot`"" -or $ArgumentList -notcontains '/NORESTART') {
            throw 'The installer was not directed to the current installation.'
        }
        Set-Content -LiteralPath (Join-Path $AppRoot 'autoeq-distribution.json') '{"kind":"setup","version":"1.14.1"}'
        return [pscustomobject]@{ExitCode=0}
    }
    Write-Output $ArgumentList[0]
}
& $Handoff
""", encoding="ascii")
            env = {**os.environ, "PSModulePath": str(powershell.parent / "Modules")}
            completed = subprocess.run(
                [str(powershell), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                 "-File", str(wrapper), str(stage / "apply.ps1"), str(root)],
                capture_output=True, text=True, env=env, timeout=20, creationflags=subprocess.CREATE_NO_WINDOW,
            )
            self.assertEqual(completed.returncode, 0, completed.stderr)
            self.assertIn("--ota-result=success", completed.stdout)
            self.assertIn("Installer exit code: 0", log.read_text(encoding="utf-8-sig"))
            self.assertFalse(stage.exists())
