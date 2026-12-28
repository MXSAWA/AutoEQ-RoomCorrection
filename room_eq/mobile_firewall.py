"""A user-requested exception for a single phone and a single HTTPS listener."""
from __future__ import annotations

import base64
import ctypes
import ipaddress
import os
import secrets
import threading
import time

from .external import shell_execute
from .mobile_network import phone_ip, powershell


# No caller-supplied filenames, commands or network names cross the elevation boundary.
# Validate the listener again after UAC, and monitor its owner even if the GUI crashes.
_SCRIPT = r"""
$ErrorActionPreference='Stop'
$env:PSModulePath=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'
$localIP='@HOST@'
$phone='@PHONE@'
$port=@PORT@
$ownerId=@PID@
$name='AutoEQ-Mobile-@ID@'
$stop=[Threading.EventWaitHandle]::OpenExisting($name+'-stop')
$ready=[Threading.EventWaitHandle]::OpenExisting($name+'-ready')
$done=[Threading.EventWaitHandle]::OpenExisting($name+'-done')
$failed=[Threading.EventWaitHandle]::OpenExisting($name+'-failed')
$created=$false
try {
    $owner=Get-Process -Id $ownerId
    $exe=$owner.Path
    if (!$exe -or $owner.ProcessName -notin 'AutoEQ','python','pythonw') { throw 'Unexpected program' }
    function Test-Listener {
        if ($owner.HasExited -or $stop.WaitOne(0)) {return $false}
        return [bool](Get-NetTCPConnection -State Listen -LocalAddress $localIP -LocalPort $port -OwningProcess $ownerId -ErrorAction SilentlyContinue)
    }
    if (!(Test-Listener)) {return}
    $ip=Get-NetIPAddress -AddressFamily IPv4 -IPAddress $localIP
    if (@($ip).Count -ne 1 -or $ip.AddressState -ne 'Preferred') {throw 'Address unavailable'}
    $profile=(Get-NetConnectionProfile -InterfaceIndex $ip.InterfaceIndex).NetworkCategory.ToString().Replace('DomainAuthenticated','Domain')
    $alias=[Management.Automation.WildcardPattern]::Escape($ip.InterfaceAlias)
    if (!(Test-Listener)) {return}
    $rule=New-NetFirewallRule -Name $name -DisplayName "AutoEQ Mobile ($phone TCP $port)" -Direction Inbound -Action Allow -Enabled True -Protocol TCP -Program $exe -Profile $profile -InterfaceAlias $alias -LocalAddress $localIP -LocalPort $port -RemoteAddress $phone -EdgeTraversalPolicy Block
    $created=$true
    $actual=Get-NetFirewallRule -PolicyStore ActiveStore -Name $name
    if ($actual.Enabled -ne 'True' -or $actual.Action -ne 'Allow') {throw 'Blocked by policy'}
    [void]$ready.Set()
    $deadline=[DateTime]::UtcNow.AddMinutes(30)
    while (!$stop.WaitOne(2000) -and [DateTime]::UtcNow -lt $deadline -and (Test-Listener)) {}
} finally {
    if ($created) {
        for ($i=0;$i -lt 3;$i++) {
            try {
                Remove-NetFirewallRule -Name $name -ErrorAction Stop
                $created=$false
                break
            } catch { Start-Sleep -Milliseconds 300 }
        }
    }
    if ($created) { [void]$failed.Set() }
    [void]$done.Set()
}
"""


def _script(host, remote, port, identifier):
    if not isinstance(port, int) or not 1 <= port <= 65535:
        raise ValueError("配对端口已关闭。")
    if len(identifier) != 32 or not all(c in "0123456789abcdef" for c in identifier):
        raise ValueError("无效的连接编号。")
    return (_SCRIPT.replace("@HOST@", str(ipaddress.IPv4Address(host)))
            .replace("@PHONE@", str(ipaddress.IPv4Address(remote)))
            .replace("@PORT@", str(port)).replace("@PID@", str(os.getpid()))
            .replace("@ID@", identifier))


class _Events:
    """Session-scoped Windows events. No elevated writes to user temp files."""
    def __init__(self, identifier):
        api = ctypes.WinDLL("kernel32", use_last_error=True)
        handle = ctypes.c_void_p
        api.CreateEventW.argtypes = [handle, ctypes.c_int, ctypes.c_int, ctypes.c_wchar_p]
        api.CreateEventW.restype = handle
        api.SetEvent.argtypes = api.CloseHandle.argtypes = [handle]
        api.WaitForSingleObject.argtypes = [handle, ctypes.c_uint32]
        self.api = api
        self.handles = {}
        try:
            for signal in ("stop", "ready", "done", "failed"):
                name = f"AutoEQ-Mobile-{identifier}-{signal}"
                event = api.CreateEventW(None, True, False, name)
                if not event:
                    raise ctypes.WinError(ctypes.get_last_error())
                self.handles[signal] = event
        except OSError:
            self.close()
            raise

    def check(self, signal, ms=0):
        return self.api.WaitForSingleObject(self.handles[signal], ms) == 0

    def stop(self):
        self.api.SetEvent(self.handles["stop"])

    def close(self):
        for handle in self.handles.values():
            self.api.CloseHandle(handle)
        self.handles.clear()


class TemporaryAccess:
    def __init__(self, host, phone, port):
        self.phone = phone_ip(host, phone)
        self.identifier = secrets.token_hex(16)
        self.script = _script(host, self.phone, port, self.identifier)
        self.state = "pending"
        self._stop = threading.Event()

    def start(self):
        threading.Thread(target=self._monitor, daemon=True).start()

    def revoke(self):
        self._stop.set()

    def _monitor(self):
        try:
            events = _Events(self.identifier)
            try:
                self._run(events)
            finally:
                events.close()
        except OSError:
            self.state = "error"

    def _run(self, events):
        data = base64.b64encode(self.script.encode("utf-16-le")).decode("ascii")
        if self._stop.is_set():
            self.state = "closed"
            return
        result = shell_execute(powershell(), "runas",
                               "-NoProfile -NonInteractive -WindowStyle Hidden -EncodedCommand " + data)
        if result <= 32:
            self.state = "denied"
            return
        timeout = time.monotonic() + 25
        while not events.check("done", 150):
            if self._stop.is_set():
                events.stop()
                self.state = "closing"
            elif events.check("ready"):
                self.state = "active"
            if self.state == "pending" and time.monotonic() > timeout:
                events.stop()
                self.state = "error"
                return
            if time.monotonic() > timeout + 1810:
                self.state = "unknown"
                return
        if events.check("failed"):
            self.state = "unknown"
        elif self._stop.is_set() or events.check("ready"):
            self.state = "closed"
        else:
            self.state = "error"
