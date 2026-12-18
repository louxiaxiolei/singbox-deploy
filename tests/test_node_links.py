"""Offline URI validation and actual QR round-trip when qrencode/zbarimg are installed."""
import base64
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import quote

import node_links as n
import xray_manager as x

UUID = "12345678-1234-4234-8234-123456789abc"
KEY = base64.urlsafe_b64encode(bytes(range(32))).decode().rstrip("=")
REALITY = (f"vless://{UUID}@192.0.2.1:28100?encryption=none&security=reality&type=tcp&"
           f"flow=xtls-rprx-vision&sni=www.microsoft.com&fp=chrome&pbk={KEY}&sid=0123456789abcdef#%E7%BE%8E")
VMESS = "vmess://" + base64.b64encode(json.dumps({
    "v":"2","ps":"🇺🇸 家宽","add":"192.0.2.1","port":"1234","id":UUID,"aid":"0","net":"ws","path":"/abc"
}, ensure_ascii=False).encode()).decode()
SS = "ss://" + base64.urlsafe_b64encode(b"aes-256-gcm:test-password").decode().rstrip("=") + "@192.0.2.1:1234#ss"
SS22 = "ss://2022-blake3-aes-128-gcm:" + quote(base64.b64encode(bytes(16)).decode(), safe="") + "@192.0.2.1:1234#ss2022"
LINKS = [REALITY, VMESS, SS, SS22, "hysteria2://password@192.0.2.1:1234?sni=singbox.local&insecure=1#hy2",
         f"tuic://{UUID}:password@192.0.2.1:1234?sni=singbox.local&alpn=h3&allow_insecure=1#tuic",
         "trojan://password@192.0.2.1:1234?security=tls&sni=singbox.local#trojan",
         "anytls://password@192.0.2.1:1234?sni=singbox.local#anytls"]


class TestLinks(unittest.TestCase):
    def test_all_formats(self):
        for link in LINKS:
            with self.subTest(scheme=link.split(":")[0]):
                self.assertEqual(n.validate_text(link), link)
                self.assertEqual(n.validate_text(link + "\r\n"), link)

    def test_xray_generated(self):
        for mode in x.MODES:
            _, _, link = x.config_pair(mode, "example.com", 23456, UUID, "/test",
                                        Path("/tmp/node"), "example.com", "private", KEY, "1234")
            self.assertEqual(n.validate_text(link), link)

    @unittest.skipUnless(Path("relay-enhancement/landing_manager.py").is_file(), "relay only")
    def test_landing_generated(self):
        spec = importlib.util.spec_from_file_location("landing", "relay-enhancement/landing_manager.py")
        m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
        with patch.object(m, "tls", return_value={"enabled": True}), patch.object(m, "run", return_value=f"PrivateKey: private\nPublicKey: {KEY}\n"):
            for proto in m.PROTOS:
                _, link = m.make(proto, 23456, "example.com")
                self.assertEqual(n.validate_text(link), link)

    def test_reject_wrapped_or_invalid(self):
        bad = [REALITY[:64]+"\n"+REALITY[64:], REALITY+"\n\n", " "+REALITY,
               REALITY.replace("28100","65536"), REALITY.replace(UUID,"invalid"),
               REALITY.replace(KEY,"bad"), REALITY.replace("sid=0123456789abcdef","sid=123"),
               REALITY.replace("sni=www.microsoft.com&",""), REALITY.replace("fp=chrome","fp=chrome&fp=firefox"),
               REALITY.replace("%E7","%XZ"), VMESS[:-6]+"!", "vmess://e30=",
               SS22.replace(quote(base64.b64encode(bytes(16)).decode(), safe=""), "bad"),
               "tuic://password@example.com:443", "vless://abc@example.com:443"]
        for link in bad:
            with self.subTest(length=len(link)):
                with self.assertRaises(ValueError):
                    n.validate_text(link)

    def test_private_exports(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            a = base/"a.link"; b = base/"b.link"; c = base/"c.link"
            a.write_bytes((REALITY+"\n").encode()); b.write_bytes(VMESS.encode())
            c.write_text(REALITY[:50]+"\n"+REALITY[50:])
            result=n.export_links([a,b],base/"export")
            self.assertEqual(result.read_bytes(), (REALITY+"\n"+VMESS+"\n").encode())
            self.assertEqual(result.stat().st_mode & 0o777, 0o600)
            self.assertEqual(result.parent.stat().st_mode & 0o777, 0o700)
            with self.assertRaises(ValueError): n.export_links([c],base/"export")
            alias=base/"alias.link"; alias.symlink_to(a)
            with self.assertRaises(ValueError): n.read_link(alias)
            self.assertNotIn(alias,n.discover([base]))

    def test_qr_stdin_and_failure_cleanup(self):
        with tempfile.TemporaryDirectory() as tmp:
            base=Path(tmp); p=base/"a.link"; p.write_text(REALITY+"\n")
            calls=[]
            def mock_run(cmd, **kwargs):
                calls.append((cmd, kwargs))
                if "-o" in cmd: Path(cmd[cmd.index("-o")+1]).write_bytes(b"PNG")
            with patch.object(n.subprocess,"run",side_effect=mock_run):
                out=n.qr(p,base/"export",exe="/fake/qrencode")
            self.assertTrue(out.is_file())
            self.assertEqual(out.stat().st_mode & 0o777,0o600)
            self.assertEqual(len(calls),2)
            for cmd, kw in calls:
                self.assertNotIn(REALITY,cmd)
                self.assertEqual(kw["input"],REALITY.encode())
            with patch.object(n.subprocess,"run",side_effect=subprocess.CalledProcessError(1,["qrencode"])):
                with self.assertRaises(subprocess.CalledProcessError): n.qr(p,base/"failed",exe="/fake/qrencode")
            self.assertEqual(list((base/"failed").iterdir()), [])

    @unittest.skipUnless(shutil.which("qrencode") and shutil.which("zbarimg"), "real QR tools not installed")
    def test_real_qr_roundtrip(self):
        with tempfile.TemporaryDirectory() as tmp:
            base=Path(tmp); p=base/"node.link"; p.write_text(REALITY+"\n")
            out=n.qr(p,base/"export",exe=shutil.which("qrencode"))
            self.assertEqual(out.read_bytes()[:8],b"\x89PNG\r\n\x1a\n")
            result=subprocess.run(["zbarimg","--quiet","--raw",str(out)],capture_output=True,check=True)
            self.assertEqual(result.stdout,REALITY.encode()+b"\n")


if __name__ == "__main__":
    unittest.main()
