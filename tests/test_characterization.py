"""Characterization tests for the unMixer Python backend (Phase 2, Step 2).

These tests pin the CURRENT behaviour of the pure / contract-level
pieces of models.py, api.py and ab_run.py. Every expected value below
was produced by running the code as-is on 2026-11-25 before any
refactor step touched it -- they describe what the code does, not
what it ideally should do. If a later condense step breaks one, the
step changed behaviour and must be reverted or split.

Run:  ./venv/bin/python -m pytest tests/ -q
(also runnable under plain unittest: ./venv/bin/python -m unittest discover tests)
"""
import os
import sys
import unittest

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import ab_run
import api
import models


class TestModelRegistry(unittest.TestCase):
    def test_default_model_id(self):
        self.assertEqual(models.DEFAULT_MODEL_ID, "cdx23-single")

    def test_public_model_ids_in_registry_order(self):
        self.assertEqual(
            [m["id"] for m in models.public_models()],
            ["cdx23-single", "cdx23-ensemble", "cdx23-ensemble-s3",
             "dbs-tiger", "dbs-bsrnn", "bandit-plus", "htdemucs-ft",
             "htdemucs", "htdemucs-6s", "bs-roformer-sw", "scnet",
             "roformer-viperx", "melband-kim", "audiosep-speech",
             "deepfilternet"])

    def test_public_models_carry_no_local_paths(self):
        for entry in models.public_models():
            self.assertEqual(sorted(entry.keys()),
                             ["available", "description", "id", "name", "stems"])

    def test_first_public_model(self):
        first = models.public_models()[0]
        self.assertEqual(first["name"], "CDX23 (single)")
        self.assertEqual(first["stems"], ["dialog", "music", "effect"])
        self.assertTrue(first["available"])

    def test_unknown_model_def_is_none(self):
        self.assertIsNone(models.get_model_def("no-such-model"))

    def test_default_model_def_name(self):
        self.assertEqual(models.get_model_def("cdx23-single")["name"],
                         "CDX23 (single)")


class TestParseRangeParam(unittest.TestCase):
    def test_absent_and_empty_are_none(self):
        self.assertIsNone(api._parse_range_param(None, "start_seconds"))
        self.assertIsNone(api._parse_range_param("", "start_seconds"))
        self.assertIsNone(api._parse_range_param("  ", "start_seconds"))

    def test_numeric_string(self):
        self.assertEqual(api._parse_range_param("2.5", "start_seconds"), 2.5)
        self.assertEqual(api._parse_range_param("0", "start_seconds"), 0.0)

    def test_non_numeric_is_http_400(self):
        from fastapi import HTTPException
        with self.assertRaises(HTTPException) as ctx:
            api._parse_range_param("abc", "start_seconds")
        self.assertEqual(ctx.exception.status_code, 400)
        self.assertEqual(ctx.exception.detail,
                         "Invalid start_seconds: 'abc' is not a number")

    def test_non_finite_is_http_400(self):
        from fastapi import HTTPException
        with self.assertRaises(HTTPException) as ctx:
            api._parse_range_param("inf", "start_seconds")
        self.assertEqual(ctx.exception.status_code, 400)
        self.assertEqual(ctx.exception.detail,
                         "Invalid start_seconds: 'inf' is not finite")


class TestLevelMath(unittest.TestCase):
    def test_rms_and_peak_known_block(self):
        rms, peak = api._rms_and_peak(
            [np.array([[0.5, -0.5], [0.25, -0.25]])])
        self.assertAlmostEqual(rms, 0.39528470752104744, places=12)
        self.assertEqual(peak, 0.5)

    def test_rms_and_peak_no_blocks(self):
        self.assertEqual(api._rms_and_peak([]), (0.0, 0.0))

    def test_to_channels_broadcasts_mono(self):
        out = api._to_channels(np.array([[1.0], [2.0]]), 2)
        self.assertEqual(out.tolist(), [[1.0, 1.0], [2.0, 2.0]])

    def test_to_channels_truncates_extra(self):
        out = api._to_channels(np.array([[1.0, 2.0, 3.0]]), 2)
        self.assertEqual(out.tolist(), [[1.0, 2.0]])

    def test_stem_metrics_identical_stem_has_zero_residual(self):
        mix = np.array([[0.5, 0.5], [0.25, 0.25]])
        result = ab_run.stem_metrics(mix, {"dialog": mix.copy()})
        self.assertAlmostEqual(result["dialog"]["rms"],
                               0.39528470752104744, places=12)
        self.assertEqual(result["dialog"]["peak"], 0.5)
        self.assertEqual(result["residual"]["rms"], 0.0)
        self.assertAlmostEqual(result["mix_rms"],
                               0.39528470752104744, places=12)


class TestDiskInfoContract(unittest.TestCase):
    """_disk_info feeds the Swift HealthResponse.disk values; the Swift
    DiskInfo struct decodes exactly these snake_case keys."""

    def test_missing_path_returns_nones(self):
        info = api._disk_info("/definitely/not/here")
        self.assertEqual(info, {"path": "/definitely/not/here",
                                "free_bytes": None, "total_bytes": None,
                                "used_bytes": None})

    def test_real_path_key_set_and_invariant(self):
        info = api._disk_info("/")
        self.assertEqual(sorted(info.keys()),
                         ["free_bytes", "path", "total_bytes", "used_bytes"])
        self.assertEqual(info["free_bytes"] + info["used_bytes"],
                         info["total_bytes"])


if __name__ == "__main__":
    unittest.main()
