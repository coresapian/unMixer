#!/usr/bin/env python3
"""A/B runner for unMixer demixing configs (CDX23, via inference.py).

Usage (on the Mac, in the repo venv):
  python ab_run.py --input mixture.wav --out runs/baseline \
      --high_quality --shifts 3 --overlap 0.9

Writes dialog/music/effect WAVs + metrics.json (runtime, per-stem RMS/peak,
residual energy = mix - sum(stems)). No SDR: without ground-truth stems on
real film audio, RMS/residual + listening are the honest metrics.

For non-CDX23 models, produce stems with the same filenames and run:
  python ab_run.py --metrics-only --input mixture.wav --stems <dir> --out <dir>
"""
import argparse
import json
import os
import sys
import time

import numpy as np
import soundfile as sf

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))


def stem_metrics(mix, stems):
    out = {}
    total = np.zeros_like(mix, dtype=np.float64)
    for name, arr in stems.items():
        a = np.asarray(arr, dtype=np.float64)
        total += a[: len(mix)] if a.shape[0] >= mix.shape[0] else np.pad(
            a, ((0, mix.shape[0] - a.shape[0]), (0, 0)))
        out[name] = {
            "rms": float(np.sqrt(np.mean(a ** 2))) if a.size else 0.0,
            "peak": float(np.max(np.abs(a))) if a.size else 0.0,
        }
    resid = mix.astype(np.float64) - total
    out["residual"] = {"rms": float(np.sqrt(np.mean(resid ** 2)))}
    out["mix_rms"] = float(np.sqrt(np.mean(mix.astype(np.float64) ** 2)))
    return out


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--input", required=True, help="44.1kHz stereo mix WAV")
    p.add_argument("--out", required=True)
    p.add_argument("--stems", help="existing stems dir (metrics-only mode)")
    p.add_argument("--metrics-only", action="store_true")
    p.add_argument("--high_quality", action="store_true")
    p.add_argument("--shifts", type=int, default=1)
    p.add_argument("--overlap", type=float, default=0.8)
    p.add_argument("--name", default="")
    args = p.parse_args()

    os.makedirs(args.out, exist_ok=True)
    mix, sr = sf.read(args.input, always_2d=True)
    if sr != 44100:
        raise SystemExit(f"expected 44100 Hz input, got {sr}")

    if args.metrics_only:
        stems = {}
        for name in ("dialog", "music", "effect"):
            path = os.path.join(args.stems, f"{name}.wav")
            if os.path.isfile(path):
                stems[name], _ = sf.read(path, always_2d=True)
        metrics = {"name": args.name, "mode": "metrics-only",
                   "metrics": stem_metrics(mix, stems)}
    else:
        import torch
        from inference import Demucs4_SeparationModel

        model = Demucs4_SeparationModel({
            "cpu": True, "high_quality": args.high_quality,
            "shifts": args.shifts, "overlap": args.overlap})
        device = "cpu"
        if torch.backends.mps.is_available():
            try:
                model.models = [m.to("mps") for m in model.models]
                model.device = "mps"
                device = "mps"
            except Exception as e:
                print(f"MPS move failed ({e}); staying on CPU", flush=True)
        t0 = time.time()
        result, _ = model.separate_music_file(mix, sr)
        elapsed = time.time() - t0
        for name in ("dialog", "music", "effect"):
            sf.write(os.path.join(args.out, f"{name}.wav"),
                     result[name], sr, subtype="PCM_16")
        metrics = {
            "name": args.name or ("ensemble" if args.high_quality else "baseline"),
            "high_quality": args.high_quality, "shifts": args.shifts,
            "overlap": args.overlap, "device": device,
            "runtime_s": round(elapsed, 1),
            "input_seconds": round(len(mix) / sr, 2),
            "metrics": stem_metrics(mix, result),
        }
    with open(os.path.join(args.out, "metrics.json"), "w") as fh:
        json.dump(metrics, fh, indent=2)
    print(json.dumps(metrics, indent=2))


if __name__ == "__main__":
    main()
