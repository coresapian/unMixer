#!/usr/bin/env python3
"""
MVSEP-CDX23 Cinematic Sound Demixing - local web GUI.

Upload a video (or audio) file, the server extracts the audio track with
ffmpeg, runs the ZFTurbo CDX23 HTDemucs model (3 stems: dialog / music /
effect) and returns downloadable stems.

Run:  ./start.sh
URL:  http://127.0.0.1:7860   (localhost only)
"""
import contextlib
import errno
import fcntl
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import uuid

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

# Refuse absurdly long inputs: the model loads the whole waveform into RAM.
MAX_DURATION_S = 3 * 3600  # 3 hours

# Audit batch 4 (H1), tightened in round 2 to the auditor's detailed
# specification: the whitelist is "file" ONLY. Round 1 also allowed
# crypto/data, but no code path here reads encrypted (HLS AES) or
# data: inputs - uploads are plain local media files. -nostdin rides
# along at every call site. No http/https/rtp/rtmp/tcp.
FFMPEG_PROTOCOL_WHITELIST = "file"

# H1 (round 2): playlist/concat extensions are rejected before any
# probe or extraction - a playlist is a list of other files/URLs,
# not media. api.py shares this set.
PLAYLIST_EXTENSIONS = frozenset({
    ".m3u", ".m3u8", ".pls", ".xspf", ".asx", ".cue", ".smil", ".ram",
})

# Audit batch 4 (H3): extraction is disk-bounded. The extracted WAV can
# be several times the upload size, so extraction requires the flat
# reserve plus the expansion factor times the input size in free
# space, and the extracted file itself is capped.
_EXTRACT_EXPANSION = 4
_EXTRACT_RESERVE_BYTES = 1024 * 1024 * 1024
def _env_positive_int(name, default):
    """Integer env override that must be positive; a bad value is a
    clear startup error, never a traceback or a silent ignore (audit
    batch 4 round 2, LOW: env validation)."""
    raw = os.environ.get(name)
    if raw is None or str(raw).strip() == "":
        return default
    try:
        value = int(str(raw).strip())
    except ValueError:
        raise SystemExit(f"[gui] {name} must be an integer, got {raw!r}.")
    if value <= 0:
        raise SystemExit(f"[gui] {name} must be positive, got {value}.")
    return value


MAX_EXTRACTED_BYTES = _env_positive_int(
    "UNMIXER_MAX_EXTRACTED_BYTES", 16 * 1024 * 1024 * 1024)

DEVICE = "mps" if torch.backends.mps.is_available() else "cpu"

_model = None
_model_lock = threading.Lock()

_demix_thread_lock = threading.Lock()


def _demix_lock_path():
    # Honor the same override api.py uses, so both entry points serialize
    # against each other even when the API's outputs moved.
    return os.path.join(os.environ.get("UNMIXER_OUTPUTS") or OUTPUT_ROOT,
                        ".demix.lock")


@contextlib.contextmanager
def demix_lock():
    """Serialize demixing across threads AND processes.

    Two concurrent forwards on the shared model risk memory spikes (the
    whole waveform is processed at once) and MPS driver contention, so
    only one demix runs at a time anywhere on this machine.
    """
    with _demix_thread_lock:
        with open(_demix_lock_path(), "w") as fh:
            fcntl.flock(fh, fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(fh, fcntl.LOCK_UN)


_model_config = None


def _resolve_model_config(high_quality, shifts, overlap):
    """Env defaults (for A/B runs) overridden by explicit args.

    UNMIXER_HIGH_QUALITY=1, UNMIXER_SHIFTS, UNMIXER_OVERLAP.
    Defaults match the old behaviour: single checkpoint, shifts=1, overlap=0.8.
    """
    if high_quality is None:
        high_quality = os.environ.get("UNMIXER_HIGH_QUALITY", "") in ("1", "true", "yes")
    if shifts is None:
        shifts = int(os.environ.get("UNMIXER_SHIFTS", "1"))
    if overlap is None:
        overlap = float(os.environ.get("UNMIXER_OVERLAP", "0.8"))
    return (bool(high_quality), int(shifts), float(overlap))


def get_model(high_quality=None, shifts=None, overlap=None):
    """Lazy singleton; thread-safe so concurrent first-requests load only once.

    Reloads if a different config is requested than the loaded one, so the
    app/API can serve the 3-checkpoint ensemble without a code change.
    A/B scripts should still prefer separate processes per config.
    """
    global _model, _model_config
    config = _resolve_model_config(high_quality, shifts, overlap)
    if _model is None or _model_config != config:
        with _model_lock:
            if _model is None or _model_config != config:
                print(f"[gui] loading CDX23 model (high_quality={config[0]}, "
                      f"shifts={config[1]}, overlap={config[2]})...", flush=True)
                t0 = time.time()
                _model = Demucs4_SeparationModel(
                    {"cpu": True, "high_quality": config[0],
                     "shifts": config[1], "overlap": config[2]})
                _model_config = config
                if DEVICE == "mps":
                    try:
                        _model.models = [m.to("mps") for m in _model.models]
                        _model.device = "mps"
                        # real 1s forward pass - proves MPS works before serving
                        probe = np.zeros((44100, 2), dtype=np.float32)
                        _model.separate_music_file(probe, 44100)
                        del probe
                    except Exception as e:
                        print(f"[gui] MPS failed ({e}); falling back to CPU", flush=True)
                        _model = Demucs4_SeparationModel(
                            {"cpu": True, "high_quality": config[0],
                             "shifts": config[1], "overlap": config[2]})
                print(f"[gui] model loaded on {_model.device} in {time.time() - t0:.1f}s",
                      flush=True)
    return _model


def _find_ffmpeg():
    """ffmpeg usually lives in /opt/homebrew/bin, which GUI-launched apps
    (Finder, .app bundles) do not have on PATH. Resolve it to an absolute
    path so the backend works no matter how it was launched."""
    # Inside the .app bundle the Swift launcher sets UNMIXER_BUNDLE_BIN;
    # otherwise probe bin/ffmpeg next to this file (Resources/backend layout).
    bundle_bin = os.environ.get("UNMIXER_BUNDLE_BIN")
    if bundle_bin:
        cand = os.path.join(bundle_bin, "ffmpeg")
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    here = os.path.join(os.path.dirname(os.path.abspath(__file__)), "bin", "ffmpeg")
    if os.path.isfile(here) and os.access(here, os.X_OK):
        return here
    found = shutil.which("ffmpeg")
    if found:
        return found
    for candidate in ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


FFMPEG = _find_ffmpeg()


def extract_audio(video_path, workdir):
    """Extract 44.1kHz stereo WAV from any video/audio file via ffmpeg."""
    wav_path = os.path.join(workdir, "mixture.wav")
    if FFMPEG is None:
        raise gr.Error("ffmpeg was not found on this Mac. Install it with: brew install ffmpeg")
    # Audit batch 4 round 2 (H1): a playlist/concat input is rejected
    # before ffmpeg runs - it is a list of other files/URLs, not media.
    if os.path.splitext(str(video_path))[1].lower() in PLAYLIST_EXTENSIONS \
            or str(video_path).lower().startswith("concat:"):
        raise gr.Error("Playlist files are not accepted; "
                       "demix the media file itself.")
    # Audit batch 4 (H3): refuse to start an extraction the disk
    # cannot hold, instead of filling the disk mid-write.
    try:
        in_size = os.path.getsize(video_path)
    except OSError:
        in_size = 0
    if in_size:
        free = shutil.disk_usage(workdir).free
        need = _EXTRACT_RESERVE_BYTES + _EXTRACT_EXPANSION * in_size
        if free < need:
            raise gr.Error(
                f"Not enough free disk space to extract this file: it "
                f"can expand to about {_EXTRACT_EXPANSION}x its size, "
                f"so {need} bytes free are required ({free} available).")
    cmd = [
        FFMPEG, "-hide_banner", "-loglevel", "error", "-y",
        "-protocol_whitelist", FFMPEG_PROTOCOL_WHITELIST, "-nostdin",
        "-i", video_path, "-vn", "-ac", "2", "-ar", "44100",
        # Audit batch 4 round 2 (H3): extraction itself is
        # duration-bounded, so a source whose duration could not be
        # probed still cannot produce more than the 3h cap of audio.
        "-t", str(MAX_DURATION_S), wav_path,
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
    except FileNotFoundError:
        raise gr.Error("ffmpeg was not found on this Mac. Install it with: brew install ffmpeg")
    except subprocess.TimeoutExpired:
        raise gr.Error("ffmpeg timed out extracting audio (10 min) - the file may be corrupt.")
    if proc.returncode != 0:
        lines = (proc.stderr or "").strip().splitlines()
        detail = lines[-1] if lines else f"exit code {proc.returncode}"
        raise gr.Error(
            "Could not extract audio from that file - "
            "it may be corrupt or contain no audio stream.\n"
            f"ffmpeg said: {detail}"
        )
    if not os.path.isfile(wav_path):
        raise gr.Error("ffmpeg produced no audio output - "
                       "the file may contain no audio stream.")
    # Audit batch 4 (H3): cap the extracted artifact itself.
    if os.path.getsize(wav_path) > MAX_EXTRACTED_BYTES:
        os.unlink(wav_path)
        raise gr.Error(
            f"Extracted audio exceeds the {MAX_EXTRACTED_BYTES}-byte "
            "cap; split the file and demix it in parts.")
    return wav_path


def _demix_into(video_path, base, job_dir, progress, t_start):
    progress(0.05, desc="Extracting audio track with ffmpeg...")
    wav_path = extract_audio(video_path, job_dir)
    try:
        dur = sf.info(wav_path).duration
    except Exception:
        raise gr.Error("Could not read the extracted audio - the upload may be corrupt.")
    if dur < 1:
        raise gr.Error("Extracted audio is shorter than 1 second - nothing to demix.")
    if dur > MAX_DURATION_S:
        raise gr.Error(
            f"Audio is {dur / 3600:.1f}h long; this tool caps at 3h to avoid "
            "running out of memory. Split it first, e.g.:\n"
            "ffmpeg -i input.mp4 -ss 0 -t 10800 -c copy part1.mp4"
        )

    progress(0.15, desc="Loading demix model...")
    model = get_model()

    progress(0.25, desc=f"Demixing {dur:.1f}s of audio on {model.device} (this takes a while)...")
    with demix_lock():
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
        f"Done in {elapsed:.0f}s - demixed {dur:.1f}s of audio on "
        f"{model.device}. Stems saved to {job_dir}"
    )
    return files, status


def demix_video(video_path, progress=gr.Progress()):
    t_start = time.time()
    if not video_path:
        raise gr.Error("Please upload a video file first.")
    # Audit batch 4 (LOW, CRLF filename): the base name becomes a
    # directory prefix and part of output filenames — strip control
    # characters (incl. CR/LF) and anything non-filesystem-safe.
    raw_base = os.path.splitext(os.path.basename(video_path))[0]
    base = "".join(c if (c.isalnum() or c in "-_. ") else "_"
                   for c in raw_base).strip()[:80] or "upload"
    # mkdtemp: unique even for concurrent uploads of the same filename
    job_dir = tempfile.mkdtemp(prefix=f"{base}_{int(time.time())}_", dir=OUTPUT_ROOT)
    try:
        return _demix_into(video_path, base, job_dir, progress, t_start)
    except gr.Error:
        shutil.rmtree(job_dir, ignore_errors=True)
        raise
    except Exception as e:
        shutil.rmtree(job_dir, ignore_errors=True)
        print(f"[gui] ERROR: {e}\n{traceback.format_exc()}", flush=True)
        raise gr.Error(f"Demixing failed unexpectedly: {e}")


def find_free_port(start=7860, tries=11):
    for p in range(start, start + tries):
        with socket.socket() as s:
            try:
                s.bind(("127.0.0.1", p))
                return p
            except OSError as e:
                if e.errno not in (errno.EADDRINUSE, 48):
                    raise
    raise RuntimeError(f"No free port in {start}-{start + tries - 1}")


with gr.Blocks(title="MVSEP-CDX23 Demixer") as demo:
    gr.Markdown(
        "# \U0001f3ac MVSEP-CDX23 Cinematic Sound Demixing\n"
        "Upload a video file - audio is extracted with ffmpeg and separated into "
        "**dialog / music / effect** stems. Runs locally on this Mac "
        f"(device: **{DEVICE}**)."
    )
    with gr.Row():
        inp = gr.File(
            label="Video file (mp4 / mov / m4v - drag & drop)",
            file_types=["video", "audio"],
            file_count="single",
        )
    btn = gr.Button("Demix audio", variant="primary")
    out_files = gr.Files(label="Stems (dialog / music / effect)")
    status = gr.Textbox(label="Status", interactive=False)
    btn.click(fn=demix_video, inputs=inp, outputs=[out_files, status])

if __name__ == "__main__":
    get_model()  # warm-load before serving so first upload is fast
    port = find_free_port()
    # Audit batch 4 (MEDIUM, Gradio): the GUI is authenticated and its
    # queue is capped. The password is UNMIXER_GUI_TOKEN when set, else
    # an ephemeral one generated per launch and printed to this console
    # only (the person who launched the GUI is the person who reads
    # it). The bind stays loopback-only, as before.
    gui_token = os.environ.get("UNMIXER_GUI_TOKEN") or uuid.uuid4().hex
    print(f"[gui] serving on http://127.0.0.1:{port}", flush=True)
    print(f"[gui] GUI sign-in: user 'unmixer', password {gui_token} "
          "(set UNMIXER_GUI_TOKEN to choose it)", flush=True)
    try:
        demo.queue(max_size=8, default_concurrency_limit=1)
    except TypeError:
        demo.queue(max_size=8)
    demo.launch(server_name="127.0.0.1", server_port=port, share=False,
                auth=("unmixer", gui_token), max_file_size="4gb")
