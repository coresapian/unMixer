"""Lossless native-rate demix: master rate/channels/depth preserved."""
import os
import sys
import tempfile
import unittest

import numpy as np
import soundfile as sf

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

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
