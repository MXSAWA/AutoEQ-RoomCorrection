"""Phone access tests use simulated firewall commands. No UAC or policy changes."""
import base64
import ipaddress
import secrets
import subprocess
import sys
import unittest
from unittest.mock import Mock, patch

from room_eq import mobile_network as network, mobile_firewall as firewall


class Network(unittest.TestCase):
    def setUp(self):
        adapters = [(0, "192.168.9.10", "WLAN", ipaddress.ip_network("192.168.9.0/25")),
                    (1, "192.168.9.8", "Ethernet", ipaddress.ip_network("192.168.9.0/25"))]
        self.enterContext(patch.object(network, "_adapters", return_value=adapters))

    def test_address_scoped_to_one_peer(self):
        self.assertEqual(network.phone_ip("192.168.9.10", " 192.168.9.68 "), "192.168.9.68")
        for remote in ("0.0.0.0", "192.168.9.10", "192.168.9.8", "192.168.9.0", "192.168.9.127",
                       "192.168.9.128", "192.168.9.0/25", "any", "127.0.0.1", "192.168.9.20';", "::1"):
            with self.subTest(remote=remote), self.assertRaises(ValueError):
                firewall.TemporaryAccess("192.168.9.10", remote, 50005)
        with self.assertRaises(ValueError):
            firewall.TemporaryAccess("192.168.1.10", "192.168.9.68", 50005)

    def test_denied_or_cancelled_never_marks_active(self):
        with patch.object(firewall, "shell_execute", return_value=5) as request:
            access = firewall.TemporaryAccess("192.168.9.10", "192.168.9.68", 50005)
            access._run(Mock())
            self.assertEqual(access.state, "denied")
            access.revoke()
            access._run(Mock())
            self.assertEqual(access.state, "closed")
            request.assert_called_once()

    @unittest.skipUnless(sys.platform == "win32", "Windows network policy")
    def test_default_block_is_not_proof_of_a_dropped_packet(self):
        with patch.object(network.subprocess, "run") as run:
            run.return_value.stdout = b"Public True Block True True"
            self.assertIn("默认阻止", network.firewall_hint("192.168.9.10"))
            run.return_value.stdout = b"Public True Block False True"
            self.assertIn("策略", network.firewall_hint("192.168.9.10"))
            run.side_effect = OSError()
            self.assertIn("未能", network.firewall_hint("192.168.9.10"))

    @unittest.skipUnless(sys.platform == "win32", "Windows network policy")
    def test_firewall_hint_skips_loopback_and_handles_bad_results(self):
        host = "192.168.9.10"
        with patch.object(network.subprocess, "run") as run:
            self.assertEqual(network.firewall_hint("127.0.0.1"), "")
            run.assert_not_called()
            run.return_value.stdout = b"Private False Block True True"
            self.assertNotIn("默认阻止", network.firewall_hint(host))
            run.return_value.stdout = b"Domain True Allow True True"
            self.assertIn("域网络", network.firewall_hint(host))
            for malformed in (b"\xff\xfe bad", b"Public True"):
                with self.subTest(stdout=malformed):
                    run.return_value.stdout = malformed
                    self.assertIn("未能", network.firewall_hint(host))
            run.side_effect = subprocess.TimeoutExpired("powershell.exe", 10)
            self.assertIn("未能", network.firewall_hint(host))

    @unittest.skipUnless(sys.platform == "win32", "Windows IPC")
    def test_helper_lifetime_with_only_fake_firewall_commands(self):
        # Use a real Windows event pair. Resolve the firewall commands to local test
        # functions in an unprivileged subprocess, never to system commands.
        identifier = secrets.token_hex(16)
        script = firewall._script("192.168.9.10", "192.168.9.68", 50005, identifier)
        fake = r"""
function Get-NetTCPConnection { return $true }
function Get-NetIPAddress { return [pscustomobject]@{InterfaceIndex=1; AddressState='Preferred'; InterfaceAlias='WLAN'} }
function Get-NetConnectionProfile { return [pscustomobject]@{NetworkCategory='Public'} }
function New-NetFirewallRule {
    param($Name, $DisplayName, $Direction, $Action, $Enabled, $Protocol, $Program, $Profile,
          $InterfaceAlias, $LocalAddress, $LocalPort, $RemoteAddress, $EdgeTraversalPolicy)
    if ($Direction -ne 'Inbound' -or $Action -ne 'Allow' -or $LocalPort -ne 50005 -or $Profile -ne 'Public' -or
        $LocalAddress -ne '192.168.9.10' -or $RemoteAddress -ne '192.168.9.68' -or $Protocol -ne 'TCP' -or
        $InterfaceAlias -ne 'WLAN' -or $Program -ne (Get-Process -Id $ownerId).Path) {throw 'scope'}
    $script:createdName=$Name
}
function Get-NetFirewallRule { return [pscustomobject]@{Enabled='True'; Action='Allow'} }
function Remove-NetFirewallRule {
    param ($Name)
    if ($Name -ne $script:createdName) {throw 'incorrect rule'}
    Write-Output 'removed'
}
"""
        # Prefix mock names for defense in depth even if definitions were missing.
        for name in ("New-NetFirewallRule", "Get-NetFirewallRule", "Remove-NetFirewallRule"):
            fake = fake.replace(name, name + "Mock")
            script = script.replace(name, name + "Mock")
        command = base64.b64encode((fake + script).encode("utf-16-le")).decode("ascii")
        events = firewall._Events(identifier)
        self.addCleanup(events.close)
        with subprocess.Popen([network.powershell(), "-NoProfile", "-NonInteractive", "-EncodedCommand", command],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              creationflags=subprocess.CREATE_NO_WINDOW) as proc:
            try:
                started = events.check("ready", 6000)
            finally:
                events.stop()
            out, err = proc.communicate(timeout=8)
            self.assertTrue(started, err.decode(errors="replace"))
            self.assertEqual(proc.returncode, 0, err)
            self.assertTrue(events.check("done"))
            self.assertFalse(events.check("failed"))
            self.assertIn(b"removed", out)
