#!/usr/bin/env python3
"""
MVSEP-CDX23 Cinematic Sound Demixing - local web GUI.

Upload a video (or audio) file, the server extracts the audio track with
ffmpeg, runs the ZFTurbo CDX23 HTDemucs model (3 stems: dialog / music /
effect) and returns downloadable stems.

Run:  ./start.sh
URL:  http://127.0.0.1:7860   (localhost only)
"""
import os
import sys
import shutil
import subprocess
import tempfile
import time
import traceback

import numpy as np
import soundfile as sf
import librosa
import torch
import gradio as gr

REPO_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, REPO_DIR)  # so `inference.py` is importable
from inference import Demucs4_SeparationModel

OUTPUT_ROOT = os.path.join(REPO_DIR, "outputs")
os.makedirs(OUTPUT_ROOT, exist_ok=True)

DEVICE = "mps" if torch.backends.mps.is_available() else "cpu"

_model = None


def get_model():
    global _model
    if _model is None:
        print("[gui] loading CDX23 model...", flush=True)
        t0 = time.time()
        _model = Demucs4_SeparationModel({"cpu": True})
        if DEVICE == "mps":
            try:
                _model.models = [m.to("mps") for m in _model.models]
                _model.device = "mps"
                # quick MPS sanity check
                x = torch.randn(2, 44100).to("mps")
                _ = _model.models[0].to("mps")  # noqa
                del x
            except Exception as e:
                print(f"[gui] MPS init failed ({e}); falling back to CPU", flush=True)
                _model = Demucs4_SeparationModel({"cpu": True})
                _model.device = "cpu"
        print(f"[gui] model loaded on {_model.device} in {time.time() - t0:.1f}s", flush=True)
    return _model


def extract_audio(video_path, workdir):
    """Extract 44.1kHz stereo WAV from any video/audio file via ffmpeg."""
    wav_path = os.path.join(workdir, "mixture.wav")
    cmd = [
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-y",
        "-i", video_path, "-vn", "-ac", "2", "-ar", "44100", wav_path,
    ]
    subprocess.run(cmd, check=True)
    return wav_path


def demix_video(video_path, progress=gr.Progress()):
    t_start = time.time()
    if not video_path:
        raise gr.Error("Please upload a video file first.")
    base = os.path.splitext(os.path.basename(video_path))[0]
    job_dir = os.path.join(OUTPUT_ROOT, f"{base}_{int(time.time())}")
    os.makedirs(job_dir, exist_ok=True)

    progress(0.05, desc="Extracting audio track with ffmpeg...")
    wav_path = extract_audio(video_path, job_dir)
    dur = sf.info(wav_path).duration
    if dur < 1:
        raise gr.Error("Extracted audio is shorter than 1 second.")

    progress(0.15, desc="Loading demix model...")
    model = get_model()

    progress(0.25, desc=f"Demixing {dur:.1f}s of audio on {model.device} (this takes a while)...")
    audio, sr = librosa.load(wav_path, mono=False, sr=44100)
    if len(audio.shape) == 1:
        audio = np.stack([audio, audio], axis=0)
    result, _ = model.separate_music_file(audio.T, sr)

    progress(0.9, desc="Writing stem files...")
    stems = {}
    for stem in ("dialog", "music", "effect"):
        out = os.path.join(job_dir, f"{base}_{stem}.wav")
        sf.write(out, result[stem], sr, subtype="PCM_16")
        stems[stem] = out

    progress(1.0, desc="Done.")
    files = [stems["dialog"], stems["music"], stems["effect"]]
    elapsed = time.time() - t_start
    status = (
        f"Done in {elapsed:.0f}s — demixed {dur:.1f}s of audio on "
        f"{model.device}. Stems saved to {job_dir}"
    )
    return files, status


with gr.Blocks(title="MVSEP-CDX23 Demixer") as demo:
    gr.Markdown(
        "# 🎬 MVSEP-CDX23 Cinematic Sound Demixing\n"
        "Upload a video file — audio is extracted with ffmpeg and separated into "
        "**dialog / music / effect** stems. Runs locally on this Mac "
        f"(device: **{DEVICE}**)."
    )
    with gr.Row():
        inp = gr.File(
            label="Video file (mp4 / mov / m4v — drag & drop)",
            file_types=["video", "audio"],
            file_count="single",
        )
    btn = gr.Button("Demix audio", variant="primary")
    out_files = gr.Files(label="Stems (dialog / music / effect)")
    status = gr.Textbox(label="Status", interactive=False)
    btn.click(fn=demix_video, inputs=inp, outputs=[out_files, status])

if __name__ == "__main__":
    get_model()  # warm-load before serving so first upload is fast
    demo.launch(server_name="127.0.0.1", server_port=7860, share=False)
