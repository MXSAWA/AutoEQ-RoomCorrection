"""Check and stage matching AutoEQ packages from the official GitHub releases."""

from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path, PurePosixPath, PureWindowsPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
from zipfile import ZipFile

from . import __version__
from .external import external_runtime

REPO = "MXSAWA/AutoEQ-RoomCorrection"
RELEASES_URL = f"https://github.com/{REPO}/releases"
LATEST_URL = f"https://api.github.com/repos/{REPO}/releases/latest"
MARKER = "autoeq-distribution.json"
MANAGED = ("AutoEQ.exe", "_internal", "licenses", "THIRD_PARTY_NOTICES.md", MARKER)
PACKAGE_NAMES = {"portable": "Portable.zip", "setup": "Setup.exe"}
MAX_DOWNLOAD = 250 * 1024**2
MAX_EXPANDED = 768 * 1024**2
USER_AGENT = f"AutoEQ/{__version__}"
ALLOWED_HOSTS = {
    "api.github.com", "github.com", "release-assets.githubusercontent.com",
    "objects.githubusercontent.com", "github-releases.githubusercontent.com",
}


class UpdateError(Exception):
    pass


class UpdateCancelled(UpdateError):
    pass


@dataclass(frozen=True)
class Asset:
    name: str
    url: str
    size: int | None
    sha256: str | None


@dataclass(frozen=True)
class Release:
    version: str
    notes: str
    asset: Asset | None
    checksums: Asset | None


def _version_number(version):
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]{1,5}(?:\.[0-9]{1,5}){2}", version):
        raise UpdateError("发布版本号格式无效。")
    return tuple(map(int, version.split(".")))


def install_location():
    """Only self-update packages created by the Windows release pipeline."""
    if sys.platform != "win32" or not getattr(sys, "frozen", False):
        return None, None
    executable = Path(sys.executable).resolve()
    root = executable.parent
    if executable.name.casefold() != "autoeq.exe" or not (root / "_internal").is_dir():
        return None, None
    try:
        marker = json.loads((root / MARKER).read_bytes())
        if marker.get("version") == __version__ and marker.get("kind") in PACKAGE_NAMES:
            return root, marker["kind"]
    except (OSError, ValueError, AttributeError):
        pass
    return None, None


def _asset(data, version, name, limit):
    expected = f"{RELEASES_URL}/download/v{version}/{name}"
    if data.get("browser_download_url") != expected or data.get("state") != "uploaded":
        raise UpdateError("发布附件地址或状态无效。")
    size = data.get("size")
    if type(size) is not int or not 0 < size <= limit:
        raise UpdateError("发布附件大小超出允许范围。")
    checksum = data.get("digest")
    if checksum is not None and (not isinstance(checksum, str)
                                 or not re.fullmatch(r"sha256:[0-9a-f]{64}", checksum)):
        raise UpdateError("GitHub 附件的 SHA-256 格式无效。")
    return Asset(name, expected, size, checksum[7:] if checksum else None)


def parse_latest(data, current, kind):
    if not isinstance(data, dict):
        raise UpdateError("GitHub 返回了无法识别的发布信息。")
    tag = data.get("tag_name", "")
    if data.get("prerelease") or data.get("draft") or not isinstance(tag, str) or not tag.startswith("v"):
        return None
    version = tag[1:]
    if _version_number(version) <= _version_number(current):
        return None
    notes = str(data.get("body") or "")[:12000]
    if kind is None:
        return Release(version, notes, None, None)
    raw_assets = data.get("assets")
    if not isinstance(raw_assets, list):
        raise UpdateError("GitHub 发布缺少附件清单。")
    assets = {asset.get("name"): asset for asset in raw_assets
              if isinstance(asset, dict) and isinstance(asset.get("name"), str)}
    name = f"AutoEQ-v{version}-Windows-x64-{PACKAGE_NAMES[kind]}"
    if name not in assets:
        return Release(version, notes, None, None)
    package = _asset(assets[name], version, name, MAX_DOWNLOAD)
    checksum_name = f"AutoEQ-v{version}-SHA256.txt"
    checksum = None
    if not package.sha256 and checksum_name in assets:
        checksum = _asset(assets[checksum_name], version, checksum_name, 64 * 1024)
    return Release(version, notes, package if package.sha256 or checksum else None, checksum)


def _allowed_url(url):
    parsed = urlsplit(url)
    if (parsed.scheme != "https" or parsed.netloc not in ALLOWED_HOSTS
            or parsed.username or parsed.password):
        raise UpdateError("更新链接指向了未经授权的地址。")


class GitHubRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _allowed_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _request(url, accept="application/octet-stream"):
    _allowed_url(url)
    return build_opener(GitHubRedirect()).open(Request(url, headers={
        "Accept": accept, "User-Agent": USER_AGENT, "X-GitHub-Api-Version": "2022-11-28",
    }), timeout=12)


def _check_web_release(kind, current):
    """Use the public latest-release redirect and checksum when API access is rate limited."""
    try:
        with _request(f"{RELEASES_URL}/latest", "text/html") as response:
            resolved = response.geturl().rstrip("/")
    except HTTPError as exc:
        if exc.code == 404:
            return None
        raise
    if resolved in (RELEASES_URL, f"{RELEASES_URL}/latest"):
        return None
    if not resolved.startswith(f"{RELEASES_URL}/tag/v"):
        raise UpdateError("无法识别 GitHub 上的正式发布版本。")
    version = resolved.removeprefix(f"{RELEASES_URL}/tag/v")
    if _version_number(version) <= _version_number(current):
        return None
    if kind is None:
        return Release(version, "", None, None)
    base = f"{RELEASES_URL}/download/v{version}"
    name = f"AutoEQ-v{version}-Windows-x64-{PACKAGE_NAMES[kind]}"
    try:
        with _request(f"{base}/AutoEQ-v{version}-SHA256.txt") as response:
            body = response.read(64 * 1024 + 1)
        if len(body) > 64 * 1024:
            raise UpdateError("附件校验文件超出允许大小。")
        sha256 = _parse_checksum(body.decode("ascii"), name)
    except HTTPError as exc:
        if exc.code == 404:
            return Release(version, "", None, None)
        raise
    return Release(version, "", Asset(name, f"{base}/{name}", None, sha256), None)


def check_latest(kind, current=__version__):
    try:
        try:
            with _request(LATEST_URL, "application/vnd.github+json") as response:
                body = response.read(2 * 1024**2 + 1)
        except HTTPError as exc:
            if exc.code in (403, 429):
                return _check_web_release(kind, current)
            raise
        if len(body) > 2 * 1024**2:
            raise UpdateError("发布信息超过允许大小。")
        return parse_latest(json.loads(body), current, kind)
    except HTTPError as exc:
        if exc.code == 404:
            return None
        if exc.code in (403, 429):
            raise UpdateError("GitHub 暂时限制检查次数，请稍后重试。") from exc
        raise UpdateError(f"GitHub 更新服务返回 HTTP {exc.code}。") from exc
    except (URLError, TimeoutError) as exc:
        raise UpdateError("无法连接 GitHub，请检查网络后重试。") from exc
    except (UnicodeError, ValueError) as exc:
        raise UpdateError("无法读取 GitHub 发布信息。") from exc


def _check_cancel(cancelled):
    if cancelled():
        raise UpdateCancelled("更新下载已取消。")


def _download(asset, destination, cancelled, progress):
    sha = hashlib.sha256()
    downloaded = 0
    limit = asset.size if asset.size is not None else MAX_DOWNLOAD
    with _request(asset.url) as response, destination.open("xb") as output:
        while True:
            _check_cancel(cancelled)
            block = response.read(256 * 1024)
            if not block:
                break
            downloaded += len(block)
            if downloaded > limit:
                raise UpdateError("下载大小与 GitHub 发布信息不符。")
            output.write(block)
            sha.update(block)
            progress(downloaded, asset.size or -1)
    if asset.size is not None and downloaded != asset.size:
        raise UpdateError("更新下载不完整，请重试。")
    result = sha.hexdigest()
    if asset.sha256 and result != asset.sha256:
        raise UpdateError("下载的更新包 SHA-256 校验失败。")
    return result


def _parse_checksum(manifest, name):
    for line in manifest.splitlines():
        parts = line.split(maxsplit=1)
        if (len(parts) == 2 and parts[1].lstrip("*") == name
                and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0])):
            return parts[0].lower()
    raise UpdateError("校验文件中找不到对应的更新包。")


def extract_portable(archive_path, destination, version, cancelled):
    seen = set()
    with ZipFile(archive_path) as archive:
        if sum(entry.file_size for entry in archive.infolist()) > MAX_EXPANDED:
            raise UpdateError("便携包解压大小超出允许范围。")
        for entry in archive.infolist():
            _check_cancel(cancelled)
            name = entry.filename.rstrip("/")
            parts = PurePosixPath(name).parts
            invalid = any(
                part in ("", ".", "..") or part[-1] in (" ", ".")
                or re.search(r'[<>:"\\|?*\x00-\x1f]', part)
                or PureWindowsPath(part).is_reserved()
                for part in name.split("/")
            )
            if (invalid or not parts or parts[0] != "AutoEQ" or len(parts) < 2
                    or parts[1] not in MANAGED or stat.S_ISLNK(entry.external_attr >> 16)
                    or name.casefold() in seen):
                raise UpdateError("便携包包含重复或不安全的文件路径。")
            seen.add(name.casefold())
            target = destination.joinpath(*parts[1:])
            if entry.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(entry) as source, target.open("xb") as output:
                while block := source.read(256 * 1024):
                    _check_cancel(cancelled)
                    output.write(block)
    if (not (destination / "AutoEQ.exe").is_file() or not (destination / "_internal").is_dir()
            or not (destination / "licenses").is_dir() or not (destination / "THIRD_PARTY_NOTICES.md").is_file()
            or json.loads((destination / MARKER).read_bytes()) != {"kind": "portable", "version": version}):
        raise UpdateError("便携包缺少必需文件，或与发布版本不一致。")


def update_cache():
    return Path(os.environ.get("LOCALAPPDATA", Path.home() / "AppData/Local")) / "AutoEQ" / "Updates"


def stage_update(release, root, kind, cancelled, progress):
    if release.asset is None or kind not in PACKAGE_NAMES:
        raise UpdateError("该版本没有适用的更新包。")
    cache = update_cache()
    cache.mkdir(parents=True, exist_ok=True)
    parent = root if kind == "portable" else cache
    stage = Path(tempfile.mkdtemp(prefix=".autoeq-update-", dir=parent)).resolve()
    try:
        package = stage / release.asset.name
        expected = release.asset.sha256
        if not expected:
            manifest = stage / release.checksums.name
            _download(release.checksums, manifest, cancelled, lambda *_: None)
            expected = _parse_checksum(manifest.read_text(encoding="ascii"), package.name)
        actual = _download(release.asset, package, cancelled, progress)
        if actual != expected:
            raise UpdateError("下载的更新包 SHA-256 校验失败。")
        _check_cancel(cancelled)
        progress(0, 0)
        if kind == "portable":
            extract_portable(package, stage / "payload", release.version, cancelled)
            package.unlink()
        shutil.copyfile(Path(__file__).with_name("update_apply.ps1"), stage / "apply.ps1")
        plan = {
            "root": str(root), "kind": kind, "version": release.version,
            "from_version": __version__,
            "package": package.name, "pid": os.getpid(),
            "sha256": expected,
            "log": str(cache / f"{stage.name.removeprefix('.')}.log"),
        }
        (stage / "plan.json").write_text(json.dumps(plan), encoding="ascii")
        _check_cancel(cancelled)
        return stage
    except BaseException:
        shutil.rmtree(stage, ignore_errors=True)
        raise


def launch_staged_update(stage):
    powershell = Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32/WindowsPowerShell/v1.0/powershell.exe"
    args = [str(powershell), "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
            "-File", str(stage / "apply.ps1")]
    with external_runtime():
        subprocess.Popen(args, cwd=stage.parent, creationflags=subprocess.CREATE_NO_WINDOW)
