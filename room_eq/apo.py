"""Equalizer APO 实时接入：一次授权 Include 独立文件，日常原子更新配置。

仅授予当前用户对 config/RoomEQ 子目录的修改权限；不授予主配置或安装目录
写权限，不安装常驻服务或高权限计划任务。
"""

from __future__ import annotations

import codecs
import base64
import datetime
import os
import re
import subprocess
import tempfile
import time
import uuid
import threading
from functools import wraps
from .external import launch_external, shell_execute

MARKER_BEGIN = "### RoomEQ auto-generated - DO NOT EDIT between markers ###"
MARKER_END = "### End RoomEQ ###"
NEUTRAL_GRAPHIC_EQ = "GraphicEQ: 20 0; 20000 0"
_NO_WINDOW = 0x08000000
_operation_lock = threading.RLock()


def _serialized(fn):
    @wraps(fn)
    def run(*args, **kwargs):
        with _operation_lock:
            return fn(*args, **kwargs)
    return run


# --------------------------------------------------------------- 基础路径

def _candidate_dirs() -> list[str]:
    dirs: list[str] = []
    for env in ("ProgramFiles", "ProgramFiles(x86)"):
        root = os.environ.get(env)
        if root:
            dirs.append(os.path.join(root, "EqualizerAPO", "config"))
    return dirs


def find_apo_config() -> str | None:
    """查找 Equalizer APO 的 config.txt；找不到返回 None。"""
    for d in _candidate_dirs():
        p = os.path.join(d, "config.txt")
        if os.path.isfile(p):
            return p
    try:
        import winreg

        for sub in (r"SOFTWARE\EqualizerAPO", r"SOFTWARE\WOW6432Node\EqualizerAPO"):
            try:
                with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, sub) as key:
                    value, _ = winreg.QueryValueEx(key, "ConfigPath")
                    if value:
                        p = os.path.join(str(value), "config.txt")
                        if os.path.isfile(p):
                            return p
            except OSError:
                continue
    except ImportError:
        pass
    return None


def apo_installed_dir() -> str | None:
    for d in _candidate_dirs():
        if os.path.isdir(d):
            return os.path.dirname(d)
    return None


def find_device_selector() -> str | None:
    """Equalizer APO 的设备选择器（首次挂载设备时使用）。"""
    root = apo_installed_dir()
    if not root:
        return None
    for name in ("DeviceSelector.exe", "Configurator.exe"):
        path = os.path.join(root, name)
        if os.path.isfile(path):
            return path
    return None


# --------------------------------------------------------------- 设备挂载检测

_attach_cache: dict = {"time": 0.0, "devices": []}


def attached_devices(ttl: float = 15.0) -> list[tuple[str, str]]:
    """返回已挂载 Equalizer APO 的输出设备 [(名称, GUID), ...]。

    判断依据：设备的 FxProperties 中引用了注册为 EqualizerAPO.dll 的 CLSID。
    只统计当前启用（state=1）的端点，未插入/禁用/不存在的不算。
    """
    return [
        (endpoint["display"] or endpoint["name"], endpoint["guid"])
        for endpoint in render_endpoints(ttl)
        if endpoint.get("eapo") and endpoint.get("state") == 1
    ]


def invalidate_cache() -> None:
    _attach_cache["time"] = 0.0
    _endpoint_cache["time"] = 0.0


# --------------------------------------------------------------- 端点清单

_endpoint_cache: dict = {"time": 0.0, "items": []}
_clsid_cache: dict = {}


def _clsid_is_equalizerapo(clsid: str) -> bool:
    """判断某个 APO CLSID 是否指向 EqualizerAPO.dll。"""
    if clsid in _clsid_cache:
        return _clsid_cache[clsid]
    result = False
    try:
        import winreg

        with winreg.OpenKey(
            winreg.HKEY_LOCAL_MACHINE,
            rf"SOFTWARE\Classes\CLSID\{clsid}\InprocServer32",
        ) as key:
            dll, _ = winreg.QueryValueEx(key, "")
            result = "EqualizerAPO" in str(dll)
    except OSError:
        result = False
    _clsid_cache[clsid] = result
    return result


def render_endpoints(ttl: float = 15.0) -> list[dict]:
    """列出所有输出端点。

    每项包含：guid / name（如"扬声器"）/ driver（如"Realtek(R) Audio"）/
    display（"扬声器 (Realtek(R) Audio)"，与 PortAudio 的设备名一致）/
    state（1=启用，2=禁用，4=不存在，8=未插入）/ eapo（是否挂载了 Equalizer APO）。
    """
    now = time.time()
    if now - _endpoint_cache["time"] < ttl:
        return _endpoint_cache["items"]
    items: list[dict] = []
    try:
        import winreg

        root_path = r"SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render"
        with winreg.OpenKey(winreg.HKEY_LOCAL_MACHINE, root_path) as root:
            index = 0
            while True:
                try:
                    guid = winreg.EnumKey(root, index)
                except OSError:
                    break
                index += 1
                name = ""
                driver = ""
                state = None
                try:
                    with winreg.OpenKey(root, guid) as key:
                        try:
                            state, _ = winreg.QueryValueEx(key, "DeviceState")
                        except OSError:
                            pass
                except OSError:
                    pass
                try:
                    with winreg.OpenKey(root, f"{guid}\\Properties") as props:
                        value_index = 0
                        while True:
                            try:
                                pname, pvalue, _ = winreg.EnumValue(props, value_index)
                            except OSError:
                                break
                            value_index += 1
                            key_name = pname.lower()
                            if key_name == "{a45c254e-df1c-4efd-8020-67d146a850e0},2":
                                name = str(pvalue)
                            elif key_name == "{b3f8fa53-0004-438e-9003-51a46e139bfc},6":
                                driver = str(pvalue)
                except OSError:
                    pass
                eapo = False
                try:
                    with winreg.OpenKey(root, f"{guid}\\FxProperties") as fx:
                        value_index = 0
                        while True:
                            try:
                                _, value, _ = winreg.EnumValue(fx, value_index)
                            except OSError:
                                break
                            value_index += 1
                            if not isinstance(value, str):
                                continue
                            if "EqualizerAPO" in value:
                                eapo = True
                                break
                            for clsid in re.findall(r"\{[0-9A-Fa-f\-]{36}\}", value):
                                if _clsid_is_equalizerapo(clsid):
                                    eapo = True
                                    break
                            if eapo:
                                break
                except OSError:
                    pass
                display = f"{name} ({driver})" if driver else name
                items.append(
                    {
                        "guid": guid,
                        "name": name,
                        "driver": driver,
                        "display": display,
                        "state": state,
                        "eapo": eapo,
                    }
                )
    except OSError:
        pass
    _endpoint_cache["time"] = time.time()
    _endpoint_cache["items"] = items
    return items


def _norm(text: str) -> str:
    from .audio import identity_name

    return identity_name(text)


def match_endpoint(device_name: str, endpoints: list[dict] | None = None) -> dict | None:
    """把 PortAudio 的设备名（如"耳机 (Realtek(R) Audio)"）匹配到具体端点。

    这是判断"EQ 是否作用在当前输出设备上"的关键：系统里可能存在多个同名端点
    （例如"扬声器 (Realtek(R) Audio)"与"扬声器 (ME6S)"），必须精确区分。
    """
    items = endpoints if endpoints is not None else render_endpoints()
    items = [item for item in items if item.get("state", 1) == 1]
    target = _norm(device_name)
    if not target:
        return None
    for key in ("display", "name"):
        matches = [item for item in items if _norm(item.get(key, "")) == target]
        if matches:
            return matches[0] if len(matches) == 1 else None
    return None


# --------------------------------------------------------------- 配置读写

def build_block(graphic_line: str, preamp_db_value: float, enabled: bool = True) -> str:
    """生成 RoomEQ 配置块。关闭时把处理行注释掉，便于一键恢复。"""
    now = datetime.datetime.now().strftime("%Y-%m-%d %H:%M")
    lines = [
        MARKER_BEGIN,
        f"# RoomEQ state: {'ON' if enabled else 'OFF'}",
        f"# RoomEQ updated: {now}",
    ]
    prefix = "" if enabled else "#"
    filters = [line for line in graphic_line.splitlines() if line.strip()]
    lines.append(f'{prefix}If: stage == "post-mix"')
    if filters and filters[0] == "Channel: all":
        lines.append(prefix + filters.pop(0))
    lines.append(f"{prefix}Preamp: {preamp_db_value:.1f} dB")
    lines.extend(prefix + line for line in filters)
    lines.append(f"{prefix}EndIf:")
    lines.append(MARKER_END)
    return "\n".join(lines) + "\n"


def _read_config(path: str) -> tuple[str, str]:
    with open(path, "rb") as fh:
        data = fh.read()
    return _decode_config(data)


def _decode_config(data: bytes) -> tuple[str, str]:
    if data.startswith(codecs.BOM_UTF8):
        return data.decode("utf-8-sig"), "utf-8-sig"
    return data.decode("utf-8", errors="replace"), "utf-8"


def _write_config(path: str, text: str, encoding: str) -> None:
    fd, temporary = tempfile.mkstemp(prefix=".roomeq-", suffix=".tmp", dir=os.path.dirname(os.path.abspath(path)))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(text.encode(encoding))
            fh.flush()
            os.fsync(fh.fileno())
        for attempt in range(6):
            try:
                os.replace(temporary, path)
                break
            except PermissionError:
                if attempt == 5:
                    raise
                time.sleep(0.05 * (attempt + 1))
        # 原子替换已完成；兼顾依赖写入通知的加载器。
        try:
            os.utime(path, None)
        except OSError:
            pass
    finally:
        if os.path.exists(temporary):
            os.remove(temporary)


def replace_block(config_text: str, block: str) -> str:
    pattern = re.compile(
        r"^### RoomEQ auto-generated.*?### End RoomEQ ###[ \t]*\r?\n?", re.MULTILINE | re.DOTALL
    )
    if pattern.search(config_text):
        return pattern.sub(lambda _: block, config_text, count=1)
    return config_text.rstrip() + "\n\n" + block


def read_state(path: str | None = None) -> dict:
    """返回 RoomEQ / Equalizer APO 的当前状态。"""
    path = path or find_apo_config()
    devices = attached_devices()
    state = {
        "installed": bool(path),
        "path": path,
        "attached": len(devices),
        "device_names": [name for name, _ in devices],
        "applied": False,
        "enabled": None,
    }
    if not path:
        return state
    try:
        text, _ = _read_config(path)
        if has_live_include(text):
            state["live"] = True
            text, _ = _read_config(live_config_path(path))
    except OSError:
        return state
    m = re.search(r"### RoomEQ auto-generated.*?### End RoomEQ ###", text, re.DOTALL)
    if not m:
        return state
    block = m.group(0)
    state["applied"] = True
    filters = re.findall(r"^#?((?:GraphicEQ:|Filter:[ \t]*ON[ \t]+PK\b)[^\r\n]*"
                         r"|Channel:[ \t]*(?:all|L|R)[ \t]*"
                         r"|Delay: \d+(?:\.\d+)? ms"
                         r"|# RoomEQ spatial: -?\d+ -?\d+ -?\d+\.\d+"
                         r"|Copy: L=-?\d+\.\d+\*L R=-?\d+\.\d+\*R)\r?$", block, re.MULTILINE)
    preamp = re.search(r"^#?Preamp:\s*([-+]?(?:\d+(?:\.\d*)?|\.\d+))\s*dB", block, re.MULTILINE)
    if filters and preamp:
        state["eq"] = {"text": "\n".join(line.strip() for line in filters), "preamp": float(preamp.group(1))}
    if "RoomEQ state: ON" in block:
        state["enabled"] = True
    elif "RoomEQ state: OFF" in block:
        state["enabled"] = False
    else:
        state["enabled"] = any(
            line.startswith(("GraphicEQ:", "Filter: ON PK", "Copy: L=", "Delay:")) for line in block.splitlines()
        )
    return state


def export_correction(graphic_line: str, preamp_db_value: float, path: str) -> None:
    """导出独立配置文件（可手动复制到 Equalizer APO config 目录）。"""
    block = build_block(graphic_line, preamp_db_value, True)
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(block)


# --------------------------------------------------------------- 提权与助手

def _q(text: str) -> str:
    return str(text).replace("'", "''")


def _run_elevated(script_body: str, timeout: float = 40.0) -> str:
    """以管理员身份运行一段 PowerShell（会弹出一次 UAC）。"""
    token = uuid.uuid4().hex
    result_path = os.path.join(tempfile.gettempdir(), f"roomeq_{token}.out")
    result = _q(result_path)
    body = (
        "$ErrorActionPreference = 'Stop'\n"
        f"$report = '{result}'\n"
        "try {\n"
        f"{script_body}\n"
        "  $message = 'OK'\n"
        "} catch {\n"
        "  $message = 'ERR: ' + $_.Exception.Message\n"
        "}\n"
        "$stream = [IO.File]::Open($report, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)\n"
        "try { $bytes = [Text.Encoding]::UTF8.GetBytes($message); $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }\n"
    )
    encoded = base64.b64encode(body.encode("utf-16-le")).decode("ascii")
    powershell = os.path.join(os.environ.get("SystemRoot", r"C:\Windows"),
                              "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
    rc = shell_execute(
        powershell,
        "runas",
        f"-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand {encoded}",
    )
    if rc <= 32:
        raise RuntimeError(f"未获得管理员权限（用户取消或系统拒绝，错误码 {rc}）")
    deadline = time.time() + timeout
    while time.time() < deadline:
        if os.path.exists(result_path):
            try:
                with open(result_path, encoding="utf-8-sig", errors="replace") as report:
                    text = report.read().strip()
            except PermissionError:
                time.sleep(0.1)
                continue
            try:
                os.remove(result_path)
            except OSError:
                pass
            if text.startswith("OK"):
                return text
            raise RuntimeError(
                text[5:].strip() if text.startswith("ERR:") else (text or "提权操作失败")
            )
        time.sleep(0.25)
    raise RuntimeError("提权操作超时（UAC 未确认或系统响应过慢）")


def live_config_path(config_path: str) -> str:
    return os.path.join(os.path.dirname(config_path), "RoomEQ", "correction.txt")


def integration_block() -> str:
    return MARKER_BEGIN + "\n# RoomEQ integration: live-v1\nInclude: RoomEQ\\correction.txt\n" + MARKER_END + "\n"


def has_live_include(text: str) -> bool:
    block = re.search(r"### RoomEQ auto-generated.*?### End RoomEQ ###", text, re.DOTALL)
    return bool(block and re.search(r"^Include:\s*RoomEQ[\\/]correction\.txt\s*$", block.group(), re.MULTILINE | re.IGNORECASE))


def helper_ready(config_path: str | None = None) -> bool:
    """兼容旧界面名称：检查独立 EQ 文件是否接入且可写。"""
    config_path = config_path or find_apo_config()
    if not config_path:
        return False
    try:
        text, _ = _read_config(config_path)
        if not has_live_include(text):
            return False
        with open(live_config_path(config_path), "r+b"):
            return True
    except OSError:
        return False


def _user_sid() -> str:
    import csv
    result = subprocess.run(["whoami", "/user", "/fo", "csv", "/nh"], capture_output=True,
                            text=True, check=True, creationflags=_NO_WINDOW, timeout=10)
    sid = next(csv.reader([result.stdout.strip()]))[-1]
    if not re.fullmatch(r"S-1-[0-9-]+", sid):
        raise RuntimeError("无法确认当前用户身份")
    return sid


@_serialized
def setup_helper(config_path: str) -> dict:
    """一次授权接入独立文件；日常应用不再运行高权限任务。"""
    if not config_path:
        return {"ok": False, "message": "请先安装 Equalizer APO。"}
    try:
        import hashlib
        with open(config_path, "rb") as fh:
            data = fh.read()
        text, enc = _decode_config(data)
        digest = hashlib.sha256(data).hexdigest()
        sid = _user_sid()
        target = live_config_path(config_path)
        already_live = has_live_include(text)
        initial = build_block(NEUTRAL_GRAPHIC_EQ, 0.0, False)
        script = (
            f"$root = '{_q(os.path.abspath(config_path))}'\n"
            f"$target = '{_q(os.path.abspath(target))}'\n"
            "$bytes = [IO.File]::ReadAllBytes($root)\n"
            "$hash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($bytes)).Replace('-', '')\n"
            f"if ($hash -ne '{digest}') {{ throw 'Configuration changed; please retry' }}\n"
            f"$offset = {3 if enc == 'utf-8-sig' else 0}\n"
            "$utf8 = [Text.UTF8Encoding]::new([bool]$offset, $true)\n"
            "$text = $utf8.GetString($bytes, $offset, $bytes.Length - $offset)\n"
            "$match = [regex]::Match($text, '(?ms)^### RoomEQ auto-generated.*?### End RoomEQ ###[ \t]*\r?\n?')\n"
            f"$include = '{_q(integration_block())}'\n"
            f"$initial = '{_q(initial)}'\n"
            "if ($match.Success) {\n"
            + ("    $initial = $match.Value.TrimEnd() + [char]10\n" if not already_live else "")
            + "    $newText = $text.Remove($match.Index, $match.Length).Insert($match.Index, $include)\n"
            "} else { $newText = $text.TrimEnd() + [char]10 + [char]10 + $include }\n"
            "if (!(Test-Path -LiteralPath ($root + '.roomeq.live.bak'))) { Copy-Item -LiteralPath $root -Destination ($root + '.roomeq.live.bak') }\n"
            "New-Item -ItemType Directory -Path (Split-Path $target) -Force | Out-Null\n"
            f"if ({'$false' if already_live else '$true'} -or !(Test-Path -LiteralPath $target)) {{ "
            "[IO.File]::WriteAllText($target, $initial, [Text.UTF8Encoding]::new($true)) }\n"
            "$folder = Split-Path $target\n"
            "$acl = Get-Acl -LiteralPath $folder\n"
            f"$sid = New-Object System.Security.Principal.SecurityIdentifier('{sid}')\n"
            "$rule = New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow')\n"
            "$acl.SetAccessRule($rule)\nSet-Acl -LiteralPath $folder -AclObject $acl\n"
            "$rootTemp = $root + '.roomeq.' + [Guid]::NewGuid().ToString('N') + '.tmp'\n"
            "[IO.File]::WriteAllText($rootTemp, $newText, $utf8)\n"
            "$swapBackup = $rootTemp + '.bak'\n"
            "try {\n"
            f"    if ((Get-FileHash -LiteralPath $root -Algorithm SHA256).Hash -ne '{digest}') {{ throw 'Configuration changed; please retry' }}\n"
            "    [IO.File]::Replace($rootTemp, $root, $swapBackup)\n"
            "    Remove-Item -LiteralPath $swapBackup -Force\n"
            "} finally { if (Test-Path -LiteralPath $rootTemp) { Remove-Item -LiteralPath $rootTemp -Force } }\n"
            "Unregister-ScheduledTask -TaskName 'RoomEQ_Helper' -Confirm:$false -ErrorAction SilentlyContinue\n"
        )
        _run_elevated(script, timeout=60)
        invalidate_cache()
        if not helper_ready(config_path):
            raise RuntimeError("接入后无法写入独立配置，请重试。")
        return {"ok": True, "message": "实时接入完成。日常应用和开关 EQ 无需计划任务，也不会重启音频服务。"}
    except Exception as exc:
        return {"ok": False, "message": f"实时接入未完成：{exc}"}


@_serialized
def reload_audio() -> dict:
    return {"ok": helper_ready(), "message": "新版使用配置自动加载，无需重启音频服务。"}


@_serialized
def apply_correction(graphic_line: str, preamp_db_value: float, enabled: bool = True, reload: bool = False,
                     *, expected_eq: dict | None = None) -> dict:
    """原子更新独立 EQ 文件，由 APO 自动监听；保留 reload 参数兼容旧调用。"""
    path = find_apo_config()
    if not path:
        return {"ok": False, "need_install": True, "message": "请先安装 Equalizer APO。"}
    if not helper_ready(path):
        return {"ok": False, "need_setup": True, "path": path, "message": "请先完成系统接入授权。"}
    target = live_config_path(path)
    block = build_block(graphic_line, preamp_db_value, enabled)
    try:
        if expected_eq is not None:
            state = read_state(path)
            if not state.get("enabled") or state.get("eq") != expected_eq:
                return {"ok": False, "message": "系统 EQ 已变更，请检查当前配置后重试。"}
        _write_config(target, block, "utf-8-sig")
        written, _ = _read_config(target)
        if written != block:
            raise OSError("配置写入后校验不一致")
        return {"ok": True, "path": target, "enabled": enabled, "reloaded": False,
                "message": "EQ 配置已更新，由 Equalizer APO 自动加载，无需重启音频。"}
    except OSError as exc:
        return {"ok": False, "path": target, "write_attempted": True, "message": f"配置更新失败：{exc}"}
