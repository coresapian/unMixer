#!/usr/bin/env python3
"""A/B runner for unMixer demixing configs (CDX23, via inference.py).

Usage (on the Mac, in the repo venv):
  python ab_run.py --input mixture.wav --out runs/baseline \
      --high_quality --shifts 3 --overlap 0.9

Writes dialog/music/effect WAVs + metrics.json (runtime, per-stem RMS/peak,
residual energy = mix - sum(stems)). Stems keep the input sample rate and
channel count and are written as float WAV, never depth-reduced.
No SDR: without ground-truth stems on real film audio, RMS/residual + listening are the honest metrics.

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


def _align_to_mix(arr, mix_shape):
    """Crop/zero-pad arr to mix_shape (frames, channels) for residuals."""
    aligned = np.zeros(mix_shape, dtype=np.float64)
    rows = min(arr.shape[0], mix_shape[0])
    cols = min(arr.shape[1], mix_shape[1]) if arr.ndim > 1 else 1
    aligned[:rows, :cols] = arr[:rows, :cols] if arr.ndim > 1 else arr[:rows, None]
    return aligned


def write_stems(out_dir, result, sample_rate):
    """Write stems at the native rate/channel count as float WAV."""
    for name in ("dialog", "music", "effect"):
        sf.write(os.path.join(out_dir, f"{name}.wav"),
                 np.asarray(result[name], dtype=np.float32),
                 sample_rate, subtype="FLOAT")


def stem_metrics(mix, stems):
    out = {}
    total = np.zeros_like(mix, dtype=np.float64)
    for name, arr in stems.items():
        a = np.asarray(arr, dtype=np.float64)
        if a.ndim == 1:
            a = a[:, None]
        total += _align_to_mix(a, mix.shape)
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
    p.add_argument("--input", required=True, help="mix WAV, any sample rate / channel count; "
                       "stems keep both, as float WAV")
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

    if args.metrics_only:
        stems = {}
        for name in ("dialog", "music", "effect"):
            path = os.path.join(args.stems, f"{name}.wav")
            if os.path.isfile(path):
                stems[name], stem_sr = sf.read(path, always_2d=True)
                if stem_sr != sr:
                    raise SystemExit(
                        f"stem {name}.wav is {stem_sr} Hz, input is {sr} Hz; "
                        "metrics need stems at the input rate")
        metrics = {"name": args.name, "mode": "metrics-only",
                   "sample_rate": sr, "channels": mix.shape[1],
                   "metrics": stem_metrics(mix, stems)}
    else:
        import torch
        from inference import Demucs4_SeparationModel, demix_native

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
        # Native rate/channels in and out; only the model's internal
        # copy is resampled to its 44.1 kHz stereo input (demix_native).
        result, sr = demix_native(model, args.input)
        elapsed = time.time() - t0
        write_stems(args.out, result, sr)
        metrics = {
            "name": args.name or ("ensemble" if args.high_quality else "baseline"),
            "high_quality": args.high_quality, "shifts": args.shifts,
            "overlap": args.overlap, "device": device,
            "sample_rate": sr, "channels": mix.shape[1],
            "runtime_s": round(elapsed, 1),
            "input_seconds": round(len(mix) / sr, 2),
            "metrics": stem_metrics(mix, result),
        }
    with open(os.path.join(args.out, "metrics.json"), "w") as fh:
        json.dump(metrics, fh, indent=2)
    print(json.dumps(metrics, indent=2))


if __name__ == "__main__":
    main()
