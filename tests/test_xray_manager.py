"""Offline tests; set XRAY_TEST_BIN to additionally validate all configs with Xray."""
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import uuid
from urllib.parse import urlparse, parse_qs

import xray_manager as m


class Tests(unittest.TestCase):
    def test_modes(self):
        for mode in m.MODES:
            with self.subTest(mode=mode):
                cfg, out, link = m.config_pair(mode, "example.com", 23456, str(uuid.uuid4()),
                                                "/test", Path("/tmp/node"), "example.com", "private", "public", "1234")
                inbound = cfg["inbounds"][0]
                argo = mode.startswith("argo")
                self.assertEqual(inbound["listen"], "127.0.0.1" if argo else "0.0.0.0")
                self.assertEqual(inbound["streamSettings"]["security"], "none" if argo else
                                 "reality" if mode == "reality" else "tls")
                self.assertNotIn("flow", inbound["settings"]["clients"][0])
                self.assertEqual(out["settings"]["vnext"][0]["port"], 443 if argo else 23456)
                q = parse_qs(urlparse(link).query)
                self.assertEqual(q["type"], ["xhttp"])
                self.assertEqual(q["mode"], ["packet-up"])
                if mode != "reality":
                    self.assertEqual(q["alpn"], ["h2" if mode == "argo-h2" else "h3"])
                    self.assertEqual(out["streamSettings"]["tlsSettings"]["alpn"], q["alpn"])
                else:
                    self.assertEqual(q["pbk"], ["public"])
                    self.assertNotIn("private", link)

    def test_digest_and_input(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "archive"
            p.write_bytes(b"archive")
            digest = hashlib.sha256(b"archive").hexdigest()
            m.verify_digest(p, "MD5= unused\nSHA2-256= " + digest)
            with self.assertRaises(ValueError):
                m.verify_digest(p, "SHA2-256= " + "0"*64)
            with self.assertRaises(ValueError):
                m.verify_digest(p, "SHA1= invalid")
        for host in ("https://example.com", "a.com:443", "a.com\n", "a;rm.com"):
            with self.assertRaises(ValueError):
                m.domain(host)
        for port in ("0", "65536", "8;9", "３"):
            with self.assertRaises(ValueError):
                m.port_number(port)

    def test_port_conflict(self):
        for udp in (True, False):
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM if udp else socket.SOCK_STREAM) as s:
                s.bind(("127.0.0.1", 0))
                with self.assertRaises(OSError):
                    m.free_port(udp, True, s.getsockname()[1])

    def test_rollback_only_owned(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            node = base / "node"
            node.mkdir()
            unit = "singbox-xray-node-test.service"
            (base / unit).touch()
            other = base / "singbox-deploy-existing.service"
            other.touch()
            with patch.object(m, "UNITS", base), patch.object(m, "service") as service:
                self.assertTrue(m.rollback(node, [unit]))
                self.assertEqual([c.args for c in service.call_args_list],
                                 [("stop", unit), ("disable", unit), ("daemon-reload",)])
            self.assertFalse(node.exists())
            self.assertTrue(other.exists())

    def test_rollback_failure_keeps_files(self):
        with tempfile.TemporaryDirectory() as d:
            node = Path(d) / "node"
            node.mkdir()
            with patch.object(m, "service", side_effect=RuntimeError("test failure")):
                self.assertFalse(m.rollback(node, ["singbox-xray-node-test.service"]))
                self.assertTrue(node.exists())

    @unittest.skipUnless(os.environ.get("XRAY_TEST_BIN"), "需提供真实 Xray 核心")
    def test_real_core(self):
        core = Path(os.environ["XRAY_TEST_BIN"]).resolve()
        self.assertTrue(m.core_version(core))
        private, public = m.keys(core)
        with tempfile.TemporaryDirectory() as d:
            node = Path(d)
            subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                            "-keyout", str(node/"key.pem"), "-out", str(node/"cert.pem"),
                            "-days", "2", "-subj", "/CN=example.com", "-addext", "subjectAltName=DNS:example.com"],
                           check=True, capture_output=True)
            m.validate_cert(node/"cert.pem", node/"key.pem", "example.com")
            for mode in m.MODES:
                with self.subTest(mode=mode):
                    cfg, out, _ = m.config_pair(mode, "example.com", 23456, str(uuid.uuid4()),
                                                 "/test", node, "example.com", private, public, "1234567890abcdef")
                    for kind, document in (("server", cfg), ("client", {"outbounds": [out]})):
                        p = node / f"{mode}-{kind}.json"
                        p.write_text(json.dumps(document))
                        result = subprocess.run([str(core), "run", "-test", "-config", str(p)],
                                                capture_output=True, text=True, timeout=20)
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
