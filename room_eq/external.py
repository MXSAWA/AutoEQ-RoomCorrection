"""隔离打包运行环境，防止外部程序误加载 RoomEQ 的 Qt 插件和 DLL。"""
from __future__ import annotations

from contextlib import contextmanager
import ctypes
import ntpath
import os
import sys
import threading

_launch_lock = threading.RLock()
_QT_KEYS = {"QT_PLUGIN_PATH", "QT_QPA_PLATFORM_PLUGIN_PATH", "QT_QPA_PLATFORM",
            "QML_IMPORT_PATH", "QML2_IMPORT_PATH"}


def clean_environment(environment: dict, bundle_dir: str | None = None) -> dict:
    clean = {key: value for key, value in environment.items() if key.upper() not in _QT_KEYS}
    if bundle_dir:
        root = ntpath.normcase(ntpath.abspath(bundle_dir))

        def bundled(entry):
            try:
                return ntpath.commonpath([root, ntpath.normcase(ntpath.abspath(entry.strip('"')))]) == root
            except ValueError:
                return False

        for key in clean:
            if key.upper() == "PATH":
                clean[key] = ";".join(part for part in clean[key].split(";") if part and not bundled(part))
    return clean


def _get_dll_directory():
    kernel = ctypes.windll.kernel32
    get = kernel.GetDllDirectoryW
    get.argtypes = [ctypes.c_uint32, ctypes.c_wchar_p]
    get.restype = ctypes.c_uint32
    size = get(0, None)
    if not size:
        return None
    buffer = ctypes.create_unicode_buffer(size + 1)
    get(len(buffer), buffer)
    return buffer.value


def _set_dll_directory(path):
    set_directory = ctypes.windll.kernel32.SetDllDirectoryW
    set_directory.argtypes = [ctypes.c_wchar_p]
    set_directory.restype = ctypes.c_int
    if not set_directory(path):
        raise ctypes.WinError()


@contextmanager
def external_runtime():
    # ShellExecute 没有 env 参数；仅在启动的短暂窗口清理并恢复进程环境。
    with _launch_lock:
        original = dict(os.environ)
        clean = clean_environment(original, getattr(sys, "_MEIPASS", None))
        changed = {key for key in original.keys() | clean.keys() if original.get(key) != clean.get(key)}
        windows = sys.platform.startswith("win")
        dll_directory = _get_dll_directory() if windows else None
        try:
            for key in changed:
                if key in clean:
                    os.environ[key] = clean[key]
                else:
                    os.environ.pop(key, None)
            if windows:
                _set_dll_directory(None)
            yield
        finally:
            try:
                if windows:
                    _set_dll_directory(dll_directory)
            finally:
                for key in changed:
                    if key in original:
                        os.environ[key] = original[key]
                    else:
                        os.environ.pop(key, None)


def _shell_execute(path, verb, parameters):
    execute = ctypes.windll.shell32.ShellExecuteW
    execute.argtypes = [ctypes.c_void_p, ctypes.c_wchar_p, ctypes.c_wchar_p,
                        ctypes.c_wchar_p, ctypes.c_wchar_p, ctypes.c_int]
    execute.restype = ctypes.c_void_p
    return execute(None, verb, path, parameters, os.path.dirname(os.path.abspath(path)), 1) or 0


def shell_execute(path: str, verb: str = "open", parameters: str | None = None) -> int:
    with external_runtime():
        return int(_shell_execute(path, verb, parameters))


def launch_external(path: str) -> bool:
    try:
        return shell_execute(path) > 32
    except OSError:
        return False
