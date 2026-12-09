"""Windows host regressions. Build the two helpers before running this file."""
import io
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

if os.name != "nt":
    raise unittest.SkipTest("Windows host tests")
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Windows"))
from runtime import RUNTIME, transfer
from network import Gate, endpoint, policy
from store import Lock, new, validate
from desktop_drop import DesktopDrop
from desktop_window import display_point
from paramiko import SFTPClient
import pywintypes


class HostTests(unittest.TestCase):
    def test_clipboard_preference_and_drop_bounds(self):
        legacy = new()
        del legacy["shareClipboard"]
        validate(legacy)
        self.assertTrue(legacy["shareClipboard"])
        legacy["shareClipboard"] = False
        validate(legacy)
        self.assertFalse(legacy["shareClipboard"])
        self.assertEqual(display_point((500, 500), (1000, 1000), (1600, 900)), (.5, .5))
        self.assertIsNone(display_point((500, 100), (1000, 1000), (1600, 900)))
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            file = root / "本地文件.txt"
            file.write_bytes(b"data")
            with DesktopDrop([file]) as batch:
                self.assertEqual(batch.files[0][1].read(), b"data")
                with self.assertRaises(OSError):
                    file.write_bytes(b"changed")
            for paths in ([], [file] * 17, [root]):
                with self.assertRaises((ValueError, OSError, pywintypes.error)):
                    DesktopDrop(paths)
            with file.open("wb") as stream:
                stream.truncate(100 * 1024**2 + 1)
            with self.assertRaises(ValueError):
                DesktopDrop([file])

    def test_workspace_and_proxy_validation(self):
        validate(new())
        self.assertEqual(endpoint("127.0.0.1:8080"), "http://127.0.0.1:8080")
        for text in ("http://a:b@test:90", "https://host:443", "http://host:80/path", "host"):
            with self.assertRaises(ValueError):
                endpoint(text)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "lock"
            first = Lock(path)
            with self.assertRaises(ValueError):
                Lock(path)
            first.close()
            Lock(path).close()

    def test_project_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "src"
            folder.mkdir()
            (folder / "子目录").mkdir()
            (folder / "子目录/.keep").write_bytes(b"hello")
            (folder / ".env").write_text("skip")
            stream = io.BytesIO()
            transfer.send(stream, folder)
            stream.seek(0)
            result = transfer.receive(stream, Path(tmp), lambda: None)
            self.assertEqual((result / "子目录/.keep").read_bytes(), b"hello")
            self.assertFalse((result / ".env").exists())
            for bad in ("../escape", "D:/escape", "NUL.txt", "file:stream", "a\\b"):
                name = bad.encode()
                packet = transfer.MAGIC + transfer.HEADER.pack(2, len(name), 0) + name
                with self.assertRaises(ValueError):
                    transfer.receive(io.BytesIO(packet), Path(tmp), self.fail)
            self.assertFalse(list(Path(tmp).glob(".workbench-*")))

    def test_policy_and_disconnect(self):
        helper = RUNTIME / "exit-policy.exe"
        sample = dict(ip="1.1.1.1", country="AU", region="Queensland", city="Brisbane", timezone="Australia/Brisbane")
        for scope in ("country", "fixed", "region", "city", "any"):
            policy(helper, sample, scope)
            with self.assertRaises(ValueError):
                policy(helper, dict(sample, country="CN"), scope)
        with patch("network.observe", return_value=sample):
            gate = Gate(helper, "http://127.0.0.1:18000", {"scope": "city"}, lambda _: None)
            try:
                gate.start()
                self.assertEqual(gate.rule["anchor"], sample)
                a, b = socket.socketpair()
                with a, b:
                    gate.active.add(a)
                    gate.revoke()
                    self.assertEqual(b.recv(1), b"")
                with patch("network.observe", return_value=dict(sample, city="Sydney")):
                    with self.assertRaises(ValueError):
                        gate.check()
                self.assertEqual(gate.expiry, 0)
            finally:
                gate.close()

    def test_recheck_measures_ip_and_reuses_only_fresh_location(self):
        from geo_fixture import GeoFixture
        from smoke_windows import fixture_proxy
        from network import observe, RateLimit
        from store import atomic_json
        with tempfile.TemporaryDirectory() as tmp, patch("store.DATA", Path(tmp)):
            root = Path(tmp)
            geo = GeoFixture(root / "cert")
            helper = RUNTIME / "exit-policy.exe"
            with fixture_proxy(root, geo) as proxy:
                sample = observe(helper, proxy, "fixed")
                geo.requests.clear()
                self.assertEqual(observe(helper, proxy, "fixed", sample), sample)
                self.assertEqual(geo.requests, [geo.primary, geo.secondary])
                geo.echo_overrides[geo.secondary] = "8.8.8.8"
                with self.assertRaises(ValueError):
                    observe(helper, proxy, "fixed", sample)
                geo.echo_overrides.clear()
                path = root / "geo-cache-v1" / (sample["ip"] + ".json")
                atomic_json(path, dict(json.loads(path.read_text(encoding="utf8")), observed=0))
                geo.retry_after["ipwho.is"] = "60"
                with self.assertRaises(RateLimit):
                    observe(helper, proxy, "fixed", sample)
                geo.retry_after.clear()
                geo.requests.clear()
                with self.assertRaises(RateLimit):
                    observe(helper, proxy, "fixed", sample)
                self.assertEqual(geo.requests, [geo.primary, geo.secondary])

    def test_live_project_helper(self):
        # Exercise the same SFTP operations SSHFS sends over the guest channel.
        with tempfile.TemporaryDirectory() as tmp:
            project = Path(tmp) / "project"
            project.mkdir()
            outside = Path(tmp) / "private"
            outside.mkdir()
            (outside / "note").write_text("private")
            import _winapi
            _winapi.CreateJunction(str(outside), str(project / "external"))
            proc = subprocess.Popen([RUNTIME / "project-share.exe", project, "rw"],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
            class Pipe:
                def get_name(self):
                    return "test-project"
                def send(self, data):
                    return proc.stdin.write(data)
                def recv(self, size):
                    return proc.stdout.read(size)
                def close(self):
                    proc.stdin.close()
            try:
                with SFTPClient(Pipe()) as client:
                    client.mkdir("/子目录")
                    with client.open("/子目录/.keep", "wb") as stream:
                        stream.write(b"saved")
                    self.assertEqual((project / "子目录/.keep").read_bytes(), b"saved")
                    client.posix_rename("/子目录/.keep", "/renamed")
                    with self.assertRaises(OSError):
                        client.open("/external/note")
                    client.remove("/renamed")
                    self.assertFalse((project / "renamed").exists())
            finally:
                proc.stdin.close()
                proc.wait(timeout=5)
                proc.stdout.close()


if __name__ == "__main__":
    unittest.main()
