"""Lossless native-rate demix: master rate/channels/depth preserved."""
import json
import os
import subprocess
import sys
import tempfile
import unittest

import numpy as np
import soundfile as sf

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import ab_run
from inference import demix_native


class FakeModel:
    def separate_music_file(self, audio, sample_rate):
        assert sample_rate == 44100
        assert audio.shape[1] == 2
        return ({name: audio.copy() for name in ("dialog", "music", "effect")},
                {})


class TestDemixNative(unittest.TestCase):
    def test_native_rate_and_channels_preserved(self):
        sr, channels = 48000, 4
        data = np.random.default_rng(1).standard_normal(
            (sr // 2, channels)).astype(np.float32) * 0.1
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "in.wav")
            sf.write(path, data, sr, subtype="FLOAT")
            stems, out_sr = demix_native(FakeModel(), path)
        self.assertEqual(out_sr, sr)
        for stem in stems.values():
            self.assertEqual(stem.shape[1], channels)
            self.assertAlmostEqual(stem.shape[0], data.shape[0], delta=64)

    def test_ab_run_writes_native_float_stems(self):
        sr, channels = 48000, 4
        stem = (np.random.default_rng(2).standard_normal((sr // 4, channels))
                .astype(np.float32) * 0.1)
        result = {name: stem for name in ("dialog", "music", "effect")}
        with tempfile.TemporaryDirectory() as tmp:
            ab_run.write_stems(tmp, result, sr)
            for name in result:
                info = sf.info(os.path.join(tmp, f"{name}.wav"))
                self.assertEqual(info.samplerate, sr, name)
                self.assertEqual(info.channels, channels, name)
                self.assertEqual(info.subtype, "FLOAT", name)

    def test_ab_run_metrics_only_accepts_non_44100(self):
        sr, channels = 48000, 4
        data = (np.random.default_rng(3).standard_normal((sr // 4, channels))
                .astype(np.float32) * 0.1)
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        with tempfile.TemporaryDirectory() as tmp:
            mix_path = os.path.join(tmp, "mix.wav")
            sf.write(mix_path, data, sr, subtype="FLOAT")
            stems_dir = os.path.join(tmp, "stems")
            os.makedirs(stems_dir)
            ab_run.write_stems(stems_dir,
                               {n: data / 3 for n in
                                ("dialog", "music", "effect")}, sr)
            out_dir = os.path.join(tmp, "out")
            subprocess.run(
                [sys.executable, os.path.join(root, "ab_run.py"),
                 "--metrics-only", "--input", mix_path,
                 "--stems", stems_dir, "--out", out_dir],
                check=True, capture_output=True, text=True)
            metrics = json.load(open(os.path.join(out_dir, "metrics.json")))
        self.assertEqual(metrics["sample_rate"], sr)
        self.assertEqual(metrics["channels"], channels)
        self.assertAlmostEqual(metrics["metrics"]["residual"]["rms"], 0.0,
                               places=6)

    def test_ab_run_source_keeps_native_float(self):
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        src = open(os.path.join(root, "ab_run.py")).read()
        self.assertNotIn('subtype="PCM_16"', src)
        self.assertNotIn("expected 44100", src)
        self.assertIn("demix_native", src)
        self.assertIn('subtype="FLOAT"', src)

    def test_no_resample_or_downmix_in_extraction_code(self):
        root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        for name in ("app.py", "api.py"):
            src = open(os.path.join(root, name)).read()
            self.assertNotIn('"-ac", "2"', src, name)
            self.assertNotIn('"-ar", "44100"', src, name)
            self.assertIn("pcm_f32le", src, name)
            self.assertNotIn('subtype="PCM_16"', src, name)


if __name__ == "__main__":
    unittest.main()
