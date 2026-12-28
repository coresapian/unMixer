"""Audit batch 4 ROUND 2 reconciliation regression tests.

Round 1 was built from the board headlines; these tests pin the
auditor's DETAILED specification (board entry 68, updates 159-161):
file-only protocol whitelist + -nostdin, playlist/format rejection,
ffprobe-time duration cap, fail-closed token, docs off, single-
component jobDirName, terminal-only eviction, env validation, and
checkpoint temp cap/quarantine.

Run with the repo venv:
    ./venv/bin/python -m pytest tests/test_batch4_reconciliation.py -q
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

import api
import app as gui
import inference


class TestH1FileOnlyWhitelist(unittest.TestCase):
    def test_whitelist_is_file_only(self):
        self.assertEqual(api.FFMPEG_PROTOCOL_WHITELIST, "file")
        self.assertEqual(gui.FFMPEG_PROTOCOL_WHITELIST, "file")

    def test_extract_carries_nostdin_and_duration_cap(self):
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
        cmd = captured["cmd"]
        self.assertIn("-nostdin", cmd)
        self.assertLess(cmd.index("-nostdin"), cmd.index("-i"))
        self.assertEqual(cmd[cmd.index("-t") + 1], str(gui.MAX_DURATION_S))

    def test_m3u8_playlist_rejected_before_ffmpeg(self):
        # An m3u8 referencing http and local files must be rejected
        # before ffmpeg runs at all - no connection, no local read.
        with tempfile.TemporaryDirectory() as d:
            src = os.path.join(d, "evil.m3u8")
            with open(src, "w") as f:
                f.write("#EXTM3U\nhttp://169.254.169.254/x\n/etc/passwd\n")
            with mock.patch.object(gui, "FFMPEG", "/usr/bin/ffmpeg"), \
                    mock.patch("subprocess.run") as run:
                with self.assertRaises(Exception):
                    gui.extract_audio(src, d)
            run.assert_not_called()

    def test_format_allowlist(self):
        self.assertTrue(api._format_is_allowed("mov,mp4,m4a,3gp,3g2,mj2"))
        self.assertTrue(api._format_is_allowed("matroska,webm"))
        self.assertTrue(api._format_is_allowed("wav"))
        self.assertFalse(api._format_is_allowed("hls"))
        self.assertFalse(api._format_is_allowed("concat"))
        self.assertFalse(api._format_is_allowed("mp4,concat"))
        self.assertFalse(api._format_is_allowed(""))
        self.assertFalse(api._format_is_allowed(None))


class TestSingleComponentName(unittest.TestCase):
    def test_plain_names_pass(self):
        self.assertTrue(api._is_single_component_name("clip_abc123def"))
        self.assertTrue(api._is_single_component_name("my file_x1"))

    def test_traversal_shapes_fail(self):
        for bad in ("", ".", "..", "..evil", "../x", "a/b", "a\\b",
                    "/abs", "a\x00b", None):
            self.assertFalse(api._is_single_component_name(bad), bad)

    def test_load_persisted_jobs_skips_dotdot_tail(self):
        with tempfile.TemporaryDirectory() as root:
            good_dir = os.path.join(root, "job_good1")
            evil_dir = os.path.join(root, ".._evil")
            for d in (good_dir, evil_dir):
                os.makedirs(d)
                with open(os.path.join(d, "upload.mp4"), "wb") as f:
                    f.write(b"x")
            records = []
            for jid, jd in (("good1", good_dir), ("evil1", evil_dir)):
                records.append({
                    "job_id": jid, "job_dir": jd,
                    "upload_path": os.path.join(jd, "upload.mp4"),
                    "status": "done", "filename": "x.mp4",
                    "created_at": time.time(),
                    "completed_at": time.time(), "stems": {},
                    "metrics": {"runtime_seconds": 1.0},
                })
            history = os.path.join(root, "jobs.json")
            with open(history, "w") as f:
                json.dump({"jobs": records}, f)
            with mock.patch.object(api, "OUTPUTS_ROOT", root), \
                    mock.patch.object(api, "HISTORY_FILE", history), \
                    mock.patch.object(api, "_jobs", {}):
                restored, skipped, _ = api._load_persisted_jobs()
                self.assertIn("good1", api._jobs)
                self.assertNotIn("evil1", api._jobs)
            self.assertEqual(restored, 1)
            self.assertGreaterEqual(skipped, 1)


class TestPruneTerminalOnly(unittest.TestCase):
    def test_prune_removes_only_terminal_jobs(self):
        with tempfile.TemporaryDirectory() as root:
            old = time.time() - 30 * 86400
            jobs = {}
            for jid, status in (("a", "done"), ("b", "error"),
                                ("c", "cancelled"), ("d", "queued"),
                                ("e", "extracting")):
                d = os.path.join(root, f"job_{jid}")
                os.makedirs(d)
                jobs[jid] = {"status": status, "job_dir": d,
                             "completed_at": old, "created_at": old}
            history = os.path.join(root, "jobs.json")
            with mock.patch.object(api, "_jobs", jobs), \
                    mock.patch.object(api, "OUTPUTS_ROOT", root), \
                    mock.patch.object(api, "HISTORY_FILE", history):
                api._prune_old_jobs()
            for jid in ("a", "b", "c"):
                self.assertNotIn(jid, jobs)
                self.assertFalse(os.path.exists(os.path.join(root, f"job_{jid}")))
            for jid in ("d", "e"):
                self.assertIn(jid, jobs)
                self.assertTrue(os.path.isdir(os.path.join(root, f"job_{jid}")))


class TestEnvValidation(unittest.TestCase):
    def _import_api(self, extra_env):
        env = dict(os.environ)
        env.update(extra_env)
        return subprocess.run(
            [sys.executable, "-c", "import api"], cwd=REPO, env=env,
            capture_output=True, text=True, timeout=600)

    def test_bad_port_fails_startup_clearly(self):
        proc = self._import_api({"UNMIXER_PORT": "not-a-port"})
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("UNMIXER_PORT", proc.stderr)

    def test_negative_queue_cap_fails_startup_clearly(self):
        proc = self._import_api({"UNMIXER_MAX_QUEUE": "-3"})
        self.assertNotEqual(proc.returncode, 0)
        self.assertIn("UNMIXER_MAX_QUEUE", proc.stderr)


class _ClientMixin:
    @classmethod
    def setUpClass(cls):
        try:
            from fastapi.testclient import TestClient
        except Exception as e:  # pragma: no cover
            raise unittest.SkipTest(f"TestClient unavailable: {e}")
        cls.client = TestClient(api.api, raise_server_exceptions=False)

    def _get(self, path, env):
        with mock.patch.dict(os.environ, env):
            return self.client.get(path, headers={"host": "127.0.0.1:7861"})


@unittest.skipIf(api._LOCAL_TOKEN, "test env unexpectedly has a token set")
class TestFailClosedToken(_ClientMixin, unittest.TestCase):
    def test_no_token_no_optin_is_503_but_identity_answers(self):
        env = dict(os.environ)
        env.pop("UNMIXER_ALLOW_UNAUTHENTICATED", None)
        with mock.patch.dict(os.environ, env, clear=True):
            r = self.client.get("/api/health",
                                headers={"host": "127.0.0.1:7861"})
            self.assertEqual(r.status_code, 503)
            r = self.client.get("/api/identity",
                                headers={"host": "127.0.0.1:7861"})
            self.assertEqual(r.status_code, 200)

    def test_explicit_optin_allows(self):
        r = self._get("/api/health", {"UNMIXER_ALLOW_UNAUTHENTICATED": "1"})
        self.assertEqual(r.status_code, 200)
        self.assertTrue(r.json().get("ok"))

    def test_docs_are_off(self):
        env = {"UNMIXER_ALLOW_UNAUTHENTICATED": "1"}
        self.assertEqual(self._get("/docs", env).status_code, 404)
        self.assertEqual(self._get("/openapi.json", env).status_code, 404)
        self.assertEqual(self._get("/redoc", env).status_code, 404)


class TestTokenRotationRejectsOld(_ClientMixin, unittest.TestCase):
    """H2 (round 2): after rotation, the pre-rotation token gets 401
    and the new token is accepted - the squatter-recording case."""

    def test_old_token_401_after_rotation(self):
        old_tok = "round2-old-token-value"
        new_tok = "round2-new-token-value"
        with mock.patch.object(api, "_LOCAL_TOKEN", old_tok):
            r = self.client.get(
                "/api/health",
                headers={"host": "127.0.0.1:7861",
                         "authorization": f"Bearer {old_tok}"})
            self.assertEqual(r.status_code, 200)
        with mock.patch.object(api, "_LOCAL_TOKEN", new_tok):
            r = self.client.get(
                "/api/health",
                headers={"host": "127.0.0.1:7861",
                         "authorization": f"Bearer {old_tok}"})
            self.assertEqual(r.status_code, 401)
            r = self.client.get(
                "/api/health",
                headers={"host": "127.0.0.1:7861",
                         "authorization": f"Bearer {new_tok}"})
            self.assertEqual(r.status_code, 200)


class TestCreateJobRejections(_ClientMixin, unittest.TestCase):
    """Create-job gates via the real ASGI app; the worker never sees
    a rejected job because every case below fails before enqueue."""

    def _post(self, filename, data, probe):
        with mock.patch.dict(os.environ,
                             {"UNMIXER_ALLOW_UNAUTHENTICATED": "1"}), \
                mock.patch.object(api, "_probe_media_info",
                                  return_value=probe) as probe_mock:
            r = self.client.post(
                "/api/jobs",
                files={"file": (filename, data, "application/octet-stream")},
                headers={"host": "127.0.0.1:7861"})
        return r, probe_mock

    def test_playlist_extension_rejected_before_probe(self):
        r, probe_mock = self._post(
            "evil.m3u8", b"#EXTM3U\nhttp://169.254.169.254/\n",
            (12.0, "hls"))
        self.assertEqual(r.status_code, 400)
        probe_mock.assert_not_called()

    def test_forged_overlong_duration_rejected(self):
        # H3: a forged 10h duration is refused at ffprobe time,
        # before extraction - not discovered after extracting.
        r, _ = self._post("clip.mp4", b"\0" * 2048,
                          (36000.0, "mov,mp4,m4a,3gp,3g2,mj2"))
        self.assertEqual(r.status_code, 400)

    def test_playlist_format_rejected_despite_media_extension(self):
        r, _ = self._post("clip.mp4", b"\0" * 2048, (12.0, "hls"))
        self.assertEqual(r.status_code, 400)


class TestCheckpointQuarantine(unittest.TestCase):
    NAME = "97d170e1-a778de4a.th"

    def test_verify_rejects_wrong_hash(self):
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, self.NAME)
            with open(p, "wb") as f:
                f.write(b"not a checkpoint")
            with self.assertRaises(RuntimeError):
                inference._verify_checkpoint(p)

    def _fake_download(self, payload_writer):
        def fake(url, dest):
            with open(dest, "wb") as f:
                payload_writer(f)
        return fake

    def test_bad_download_is_quarantined_never_placed(self):
        with tempfile.TemporaryDirectory() as d:
            model_path = os.path.join(d, self.NAME)
            with mock.patch.object(
                    inference.torch.hub, "download_url_to_file",
                    side_effect=self._fake_download(
                        lambda f: f.write(b"tampered"))):
                with self.assertRaises(RuntimeError):
                    inference._download_checkpoint(
                        "https://example.invalid/x", model_path)
            self.assertFalse(os.path.exists(model_path))
            self.assertTrue(os.path.exists(
                model_path + ".download" + inference._QUARANTINE_SUFFIX))

    def test_oversized_download_is_capped_and_quarantined(self):
        def write_big(f):
            f.seek(inference._MAX_CHECKPOINT_BYTES)
            f.write(b"x")

        with tempfile.TemporaryDirectory() as d:
            model_path = os.path.join(d, self.NAME)
            with mock.patch.object(
                    inference.torch.hub, "download_url_to_file",
                    side_effect=self._fake_download(write_big)):
                with self.assertRaises(RuntimeError):
                    inference._download_checkpoint(
                        "https://example.invalid/x", model_path)
            self.assertFalse(os.path.exists(model_path))
            self.assertTrue(os.path.exists(
                model_path + ".download" + inference._QUARANTINE_SUFFIX))


if __name__ == "__main__":
    unittest.main()
