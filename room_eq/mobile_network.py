"""Local adapter selection and read-only Windows network diagnostics."""
import ipaddress
import os
from pathlib import Path
import re
import subprocess
import sys

from .mobile_server import is_local

_VIRTUAL = re.compile(r"virtual|vpn|vmware|wsl|vbox|hyper-v|vethernet|tailscale|zerotier|"
                      r"wireguard|\btun\d*\b|\btap\d*\b|loopback|虚拟|回环", re.I)


def _adapters():
    from PySide6.QtNetwork import QNetworkInterface as Nic

    rows = []
    for nic in Nic.allInterfaces():
        if not nic.flags() & Nic.IsRunning or nic.flags() & Nic.IsLoopBack:
            continue
        name = nic.humanReadableName()
        virtual = bool(_VIRTUAL.search(name)) or nic.type() in (Nic.Virtual, Nic.Ppp)
        priority = 3 if virtual else {Nic.Wifi: 0, Nic.Ethernet: 1}.get(nic.type(), 2)
        for entry in nic.addressEntries():
            address = entry.ip().toString()
            if (not entry.ip().toIPv4Address() or not is_local(address)
                    or address.startswith("127.") or entry.prefixLength() < 1):
                continue
            network = ipaddress.IPv4Network((address, entry.prefixLength()), strict=False)
            rows.append((priority, address, name + ("（虚拟网卡）" if virtual else ""), network))
    return sorted(rows)


def interfaces():
    return {address: name for _, address, name, _ in _adapters()}


def network_hint(host):
    for _, address, _, network in _adapters():
        if host == address:
            return f"请使用同一局域网（{network}），避免访客网络和设备隔离。"
    return "请确认手机与电脑使用同一局域网。"


def phone_ip(host, text):
    try:
        phone = ipaddress.IPv4Address(text.strip())
    except ValueError:
        raise ValueError("请输入手机 Wi-Fi 详情里的完整 IPv4 地址。") from None
    rows = _adapters()
    network = next((net for _, addr, _, net in rows if addr == host), None)
    if not network:
        raise ValueError("当前地址已不可用，请重新选择网卡。")
    if (not is_local(str(phone)) or phone not in network
            or phone in (network.network_address, network.broadcast_address)
            or any(addr == str(phone) for _, addr, _, _ in rows)):
        raise ValueError(f"请输入 {network} 网段内的手机地址，不能使用电脑地址。")
    return str(phone)


def powershell():
    return str(Path(os.environ.get("SystemRoot", r"C:\Windows")) /
               "System32/WindowsPowerShell/v1.0/powershell.exe")


def firewall_hint(host):
    """Never infer that any one packet was dropped from a profile setting."""
    if sys.platform != "win32" or host.startswith("127."):
        return ""
    command = r"""
$ErrorActionPreference='Stop'
$env:PSModulePath=Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'
$ip=Get-NetIPAddress -AddressFamily IPv4 -IPAddress 'HOST'
$p=(Get-NetConnectionProfile -InterfaceIndex $ip.InterfaceIndex).NetworkCategory.ToString().Replace('DomainAuthenticated','Domain')
$f=Get-NetFirewallProfile -PolicyStore ActiveStore -Name $p
Write-Output "$p $($f.Enabled) $($f.DefaultInboundAction) $($f.AllowLocalFirewallRules) $($f.AllowInboundRules)"
""".replace("HOST", str(ipaddress.IPv4Address(host)))
    try:
        result = subprocess.run([powershell(), "-NoProfile", "-NonInteractive", "-Command", command],
                                creationflags=subprocess.CREATE_NO_WINDOW, timeout=10, capture_output=True,
                                check=True)
        kind, enabled, inbound, local, rules = result.stdout.decode("ascii").strip().split()
    except (OSError, subprocess.SubprocessError, ValueError):
        return "未能读取防火墙状态。请检查电脑的网络权限。"
    network = {"Public": "公用", "Private": "专用", "Domain": "域"}.get(kind, "当前")
    if enabled == "True":
        if local == "False" or rules == "False":
            return f"{network}网络 · 系统策略限制入站规则，请联系网络管理员。"
        if inbound == "Block":
            return f"{network}网络 · 防火墙默认阻止未放行的入站连接。"
    return f"{network}网络 · 仍需确认手机和电脑可以互访。"
