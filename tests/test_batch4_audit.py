"""Audit batch 4 regression tests for the unMixer Python backend.

Each test names the board item it pins. Run with the repo venv:
    ./venv/bin/python -m pytest tests/test_batch4_audit.py -q
"""
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import api
import app as gui


class TestH1ProtocolWhitelist(unittest.TestCase):
    def test_whitelist_is_local_only_and_shared(self):
        self.assertEqual(api.FFMPEG_PROTOCOL_WHITELIST, "file")
        self.assertEqual(gui.FFMPEG_PROTOCOL_WHITELIST,
                         api.FFMPEG_PROTOCOL_WHITELIST)
        for proto in ("http", "https", "rtmp", "tcp", "udp"):
            self.assertNotIn(proto, api.FFMPEG_PROTOCOL_WHITELIST)

    def test_trim_command_carries_whitelist_before_input(self):
        captured = {}

        def fake_run(cmd, **kwargs):
            captured["cmd"] = cmd
            with open(cmd[-1], "wb") as f:
                f.write(b"x")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with tempfile.TemporaryDirectory() as d, \
                mock.patch.object(api.gui, "FFMPEG", "/usr/bin/ffmpeg"), \
                mock.patch("subprocess.run", side_effect=fake_run):
            api._trim_audio(os.path.join(d, "in.wav"), d, 0.0, 1.0)
        cmd = captured["cmd"]
        self.assertIn("-protocol_whitelist", cmd)
        self.assertEqual(cmd[cmd.index("-protocol_whitelist") + 1],
                         "file")
        self.assertLess(cmd.index("-protocol_whitelist"),
                        cmd.index("-i"))

    def test_probe_command_carries_whitelist(self):
        captured = {}

        def fake_run(cmd, **kwargs):
            captured["cmd"] = cmd
            return subprocess.CompletedProcess(
                cmd, 0,
                '{"format": {"duration": "12.5", '
                '"format_name": "mov,mp4,m4a,3gp,3g2,mj2"}}', "")

        with tempfile.TemporaryDirectory() as d:
            probe = os.path.join(d, "ffprobe")
            with open(probe, "wb") as f:
                f.write(b"#!/bin/sh\n")
            os.chmod(probe, 0o755)
            with mock.patch.object(api.gui, "FFMPEG",
                                   os.path.join(d, "ffmpeg")), \
                    mock.patch("subprocess.run", side_effect=fake_run):
                value = api._probe_duration_seconds(
                    os.path.join(d, "in.mp4"))
        self.assertEqual(value, 12.5)
        self.assertIn("-protocol_whitelist", captured["cmd"])

    def test_extract_command_carries_whitelist(self):
        captured = {}

        def fake_run(cmd, **kwargs):
            captured["cmd"] = cmd
            with open(cmd[-1], "wb") as f:
                f.write(b"RIFF")
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with tempfile.TemporaryDirectory() as d:
            src = os.path.join(d, "in.mp4")
            with open(src, "wb") as f:
                f.write(b"\0" * 1024)
            with mock.patch.object(gui, "FFMPEG", "/usr/bin/ffmpeg"), \
                    mock.patch("subprocess.run", side_effect=fake_run):
                gui.extract_audio(src, d)
        self.assertIn("-protocol_whitelist", captured["cmd"])
        self.assertLess(captured["cmd"].index("-protocol_whitelist"),
                        captured["cmd"].index("-i"))


class TestH3DiskBounds(unittest.TestCase):
    def test_required_free_scales_with_queue(self):
        base = api._required_free_bytes(100, 0)
        self.assertEqual(base, api._MIN_FREE_BYTES + 400)
        self.assertEqual(api._required_free_bytes(100, 50),
                         api._MIN_FREE_BYTES + 4 * 150)

    def test_extraction_refuses_when_disk_cannot_hold_expansion(self):
        with tempfile.TemporaryDirectory() as d:
            src = os.path.join(d, "in.mp4")
            with open(src, "wb") as f:
                f.write(b"\0" * 4096)
            usage = mock.Mock(free=1024, total=10 ** 12, used=0)
            with mock.patch.object(gui, "FFMPEG", "/usr/bin/ffmpeg"), \
                    mock.patch("shutil.disk_usage", return_value=usage), \
                    mock.patch("subprocess.run") as run:
                with self.assertRaises(Exception):
                    gui.extract_audio(src, d)
            run.assert_not_called()


class TestMediumPathTraversal(unittest.TestCase):
    def test_is_inside_root(self):
        with tempfile.TemporaryDirectory() as root:
            inside = os.path.join(root, "job1")
            os.makedirs(inside)
            self.assertTrue(api._is_inside_root(inside, root))
            self.assertTrue(api._is_inside_root(root, root))
            self.assertFalse(api._is_inside_root(
                os.path.join(root, "..", "escape"), root))
            self.assertFalse(api._is_inside_root("/etc", root))
            self.assertFalse(api._is_inside_root("", root))

    def test_safe_rmtree_refuses_outside_and_root(self):
        with tempfile.TemporaryDirectory() as root, \
                tempfile.TemporaryDirectory() as outside:
            victim = os.path.join(outside, "keep.txt")
            with open(victim, "w") as f:
                f.write("keep")
            self.assertFalse(api._safe_rmtree(outside, root=root))
            self.assertTrue(os.path.isfile(victim))
            self.assertFalse(api._safe_rmtree(root, root=root))
            self.assertTrue(os.path.isdir(root))
            inside = os.path.join(root, "job1")
            os.makedirs(inside)
            self.assertTrue(api._safe_rmtree(inside, root=root))
            self.assertFalse(os.path.exists(inside))


class TestLowLogAndFilename(unittest.TestCase):
    def test_sanitize_log_text_redacts_bearer_and_breaks_crlf(self):
        out = api._sanitize_log_text("tok Bearer abc123\r\nforged line")
        self.assertNotIn("abc123", out)
        self.assertNotIn("\r", out)
        self.assertNotIn("\n", out)
        self.assertIn("<redacted>", out)

    def test_sanitize_upload_filename_strips_crlf(self):
        self.assertEqual(api._sanitize_upload_filename("a\r\nb.mp4"),
                         "ab.mp4")
        self.assertEqual(api._sanitize_upload_filename("\r\n"), "upload")
        self.assertEqual(api._sanitize_upload_filename("ok name.mov"),
                         "ok name.mov")


class TestMediumHostAndIdentity(unittest.TestCase):
    """Middleware behaviour via the real ASGI app (httpx TestClient)."""

    @classmethod
    def setUpClass(cls):
        try:
            from fastapi.testclient import TestClient
        except Exception as e:  # pragma: no cover
            raise unittest.SkipTest(f"TestClient unavailable: {e}")
        # Round 2 fail-closed token: the in-process app has no
        # token configured, so these middleware tests opt into the
        # explicit unauthenticated dev mode (the 503 path has its
        # own tests in test_batch4_reconciliation.py).
        cls._env = mock.patch.dict(
            os.environ, {"UNMIXER_ALLOW_UNAUTHENTICATED": "1"})
        cls._env.start()
        cls.client = TestClient(api.api, raise_server_exceptions=False)

    @classmethod
    def tearDownClass(cls):
        cls._env.stop()

    def test_identity_is_unauthenticated_and_names_the_service(self):
        r = self.client.get("/api/identity",
                            headers={"host": "127.0.0.1:7861"})
        self.assertEqual(r.status_code, 200)
        self.assertEqual(r.json().get("service"), "unmixer-backend")

    def test_non_loopback_host_is_rejected(self):
        r = self.client.get("/api/identity",
                            headers={"host": "evil.example"})
        self.assertEqual(r.status_code, 403)
        r = self.client.get("/api/health",
                            headers={"host": "rebind.example:7861"})
        self.assertEqual(r.status_code, 403)

    def test_loopback_host_health_ok(self):
        r = self.client.get("/api/health",
                            headers={"host": "localhost:7861"})
        self.assertEqual(r.status_code, 200)
        self.assertTrue(r.json().get("ok"))


if __name__ == "__main__":
    unittest.main()
