#!/usr/bin/env python3
"""
MVSEP-CDX23 REST API backend (localhost only).

Serves the same demixing pipeline as the Gradio GUI (app.py) over HTTP so the
native macOS app can upload videos, poll job progress, and download stems.

Endpoints:
  GET  /api/health
  POST /api/jobs                                  multipart upload (field "file")
  GET  /api/jobs/{job_id}
  GET  /api/jobs/{job_id}/stems/{filename}        dialog.wav | music.wav | effect.wav

Run:  ./start-api.sh
URL:  http://127.0.0.1:7861   (localhost only)
"""
import os
import shutil
import socket
import sys
import tempfile
import threading
import time
import traceback
import uuid

import numpy as np
import soundfile as sf
import librosa

REPO_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, REPO_DIR)
import app as gui  # reuses extract_audio, get_model, OUTPUT_ROOT, MAX_DURATION_S
import models as model_registry

# Job outputs root. The macOS app points this at its Application Support
# container via MVDEMIXER_OUTPUTS so demixes persist outside the repo;
# default keeps the historical repo-local outputs/ (used by the Gradio GUI).
OUTPUTS_ROOT = os.environ.get("MVDEMIXER_OUTPUTS") or gui.OUTPUT_ROOT
os.makedirs(OUTPUTS_ROOT, exist_ok=True)

from fastapi import FastAPI, File, HTTPException, UploadFile
from fastapi.responses import FileResponse
import uvicorn

HOST = "127.0.0.1"
# The app launcher may override via env (e.g. testing alongside another copy).
PORT = int(os.environ.get("MVDEMIXER_PORT", "7861"))

STEM_NAMES = ("dialog", "music", "effect")

api = FastAPI(title="MVSEP-CDX23 API")

_jobs = {}
_jobs_lock = threading.Lock()
_MAX_JOBS = 200  # bound the in-memory registry; job dirs on disk are kept


def _job_view(job_id, job):
    model = model_registry.get_model_def(job.get("model_id", model_registry.DEFAULT_MODEL_ID))
    return {
        "job_id": job_id,
        "filename": job["filename"],
        "model_id": job.get("model_id", model_registry.DEFAULT_MODEL_ID),
        "model_name": model["name"] if model else job.get("model_id", ""),
        "job_dir": job["job_dir"],
        "status": job["status"],          # queued|extracting|demixing|done|error
        "progress": job["progress"],      # 0.0 - 1.0
        "message": job["message"],
        "duration": job.get("duration", 0.0),
        "stems": [
            {"name": name, "url": f"/api/jobs/{job_id}/stems/{name}.wav"}
            for name in STEM_NAMES
            if name in job["stems"]
        ],
    }


def _fail(job_id, job, message):
    with _jobs_lock:
        job["status"] = "error"
        job["progress"] = 0.0
        job["message"] = message
    print(f"[api] job {job_id} failed: {message}", flush=True)
    shutil.rmtree(job["job_dir"], ignore_errors=True)


def _run_job(job_id, job):
    t_start = time.time()
    job_dir = job["job_dir"]
    try:
        with _jobs_lock:
            job["status"] = "extracting"
            job["progress"] = 0.05
            job["message"] = "Extracting audio track with ffmpeg..."
        try:
            wav_path = gui.extract_audio(job["upload_path"], job_dir)
        except Exception as e:  # gui raises gradio gr.Error; normalize to plain text
            raise RuntimeError(str(e))
        try:
            dur = sf.info(wav_path).duration
        except Exception:
            raise RuntimeError("Could not read the extracted audio - the upload may be corrupt.")
        with _jobs_lock:
            job["duration"] = dur
        if dur < 1:
            raise RuntimeError("Extracted audio is shorter than 1 second - nothing to demix.")
        if dur > gui.MAX_DURATION_S:
            raise RuntimeError(
                f"Audio is {dur / 3600:.1f}h long; this tool caps at 3h to avoid "
                "running out of memory. Split it first, e.g.: "
                "ffmpeg -i input.mp4 -ss 0 -t 10800 -c copy part1.mp4"
            )

        with _jobs_lock:
            job["status"] = "queued"
            job["progress"] = 0.15
            job["message"] = "Waiting for the demixer \u2014 another job is running\u2026"
        model_def = model_registry.get_model_def(
            job.get("model_id", model_registry.DEFAULT_MODEL_ID))
        if model_def is None:
            raise RuntimeError(f"Unknown model: {job.get('model_id')}")
        if not model_def["available"]:
            raise RuntimeError(
                f"Model {model_def['name']} is not connected yet "
                "(its runner is missing on this machine).")

        with gui.demix_lock():
            with _jobs_lock:
                job["status"] = "demixing"
                job["progress"] = 0.5
                job["message"] = f"Demixing {dur:.1f}s of audio with {model_def['name']}..."
            stems = {}
            if model_def["type"] == "cdx23":
                model = gui.get_model(
                    high_quality=model_def["high_quality"],
                    shifts=model_def["shifts"], overlap=model_def["overlap"])
                audio, sr = librosa.load(wav_path, mono=False, sr=44100)
                if len(audio.shape) == 1:
                    audio = np.stack([audio, audio], axis=0)
                result, _ = model.separate_music_file(audio.T, sr)
                for stem in STEM_NAMES:
                    out = os.path.join(job_dir, f"{job['base']}_{stem}.wav")
                    sf.write(out, result[stem], sr, subtype="PCM_16")
                    stems[stem] = out
                device = model.device
            else:
                # Isolated-venv runner: writes dialog/music/effect WAVs
                # (silent where the model produces no stem) into a tmp dir.
                import subprocess
                run_dir = os.path.join(job_dir, "model_out")
                os.makedirs(run_dir, exist_ok=True)
                proc = subprocess.run(
                    [model_def["python"], model_def["runner"],
                     "--input", wav_path, "--out", run_dir],
                    capture_output=True, text=True)
                if proc.returncode != 0:
                    raise RuntimeError(
                        f"{model_def['name']} failed: "
                        f"{(proc.stderr or proc.stdout or '').strip().splitlines()[-1:] }")
                for stem in STEM_NAMES:
                    src = os.path.join(run_dir, f"{stem}.wav")
                    if not os.path.isfile(src):
                        raise RuntimeError(
                            f"{model_def['name']} produced no {stem}.wav")
                    out = os.path.join(job_dir, f"{job['base']}_{stem}.wav")
                    shutil.copyfile(src, out)
                    stems[stem] = out
                device = "subprocess"

        elapsed = time.time() - t_start
        with _jobs_lock:
            job["stems"] = stems
            job["status"] = "done"
            job["progress"] = 1.0
            job["message"] = (
                f"Done in {elapsed:.0f}s - demixed {dur:.1f}s of audio "
                f"with {model_def['name']} on {device}."
            )
        print(f"[api] job {job_id} done in {elapsed:.1f}s", flush=True)
    except Exception as e:
        print(f"[api] job {job_id} ERROR:\n{traceback.format_exc()}", flush=True)
        _fail(job_id, job, f"Demixing failed: {e}")


@api.get("/api/health")
def health():
    return {"ok": True}


@api.get("/api/models")
def list_models():
    return {"models": model_registry.public_models()}


@api.post("/api/jobs")
async def create_job(file: UploadFile = File(...), model: str = model_registry.DEFAULT_MODEL_ID):
    model_def = model_registry.get_model_def(model)
    if model_def is None:
        raise HTTPException(400, f"Unknown model: {model}")
    if not model_def["available"]:
        raise HTTPException(400, f"Model {model_def['name']} is not connected yet")
    original = os.path.basename(file.filename or "upload")
    raw_base = os.path.splitext(original)[0] or "upload"
    # keep the name filesystem- and header-safe (job dirs, stem files, downloads)
    base = "".join(c if (c.isalnum() or c in "-_. ") else "_" for c in raw_base).strip()[:80] or "upload"
    ext = "".join(c for c in os.path.splitext(original)[1] if c.isalnum())[:8]
    ext = ("." + ext) if ext else ""
    job_id = uuid.uuid4().hex[:12]
    job_dir = tempfile.mkdtemp(prefix=f"{base}_", dir=OUTPUTS_ROOT)
    upload_path = os.path.join(job_dir, "upload" + ext)
    try:
        with open(upload_path, "wb") as f:
            while True:
                chunk = await file.read(1024 * 1024)
                if not chunk:
                    break
                f.write(chunk)
    except Exception as e:
        shutil.rmtree(job_dir, ignore_errors=True)
        raise HTTPException(400, f"Could not save upload: {e}")
    job = {
        "filename": original,
        "model_id": model,
        "base": base,
        "job_dir": job_dir,
        "upload_path": upload_path,
        "status": "queued",
        "progress": 0.0,
        "message": "Queued.",
        "stems": {},
    }
    with _jobs_lock:
        _jobs[job_id] = job
        while len(_jobs) > _MAX_JOBS:
            _jobs.pop(next(iter(_jobs)))  # oldest first; files on disk are kept
    threading.Thread(target=_run_job, args=(job_id, job), daemon=True).start()
    return {"job_id": job_id}


@api.get("/api/jobs/{job_id}")
def job_status(job_id: str):
    with _jobs_lock:
        job = _jobs.get(job_id)
        if job is None:
            raise HTTPException(404, "Unknown job id")
        return _job_view(job_id, job)


@api.get("/api/jobs/{job_id}/stems/{filename}")
def download_stem(job_id: str, filename: str):
    if filename not in ("dialog.wav", "music.wav", "effect.wav"):
        raise HTTPException(404, "Unknown stem")
    name = filename[:-4]
    with _jobs_lock:
        job = _jobs.get(job_id)
        if job is None or job["status"] != "done" or name not in job["stems"]:
            raise HTTPException(404, "Stem not available")
        path = job["stems"][name]
        job_dir = os.path.realpath(job["job_dir"])
    # belt-and-braces: the served file must live inside this job's dir
    real = os.path.realpath(path)
    if os.path.dirname(real) != job_dir or not os.path.isfile(real):
        raise HTTPException(404, "Stem not available")
    return FileResponse(real, media_type="audio/wav",
                        filename=f"{job['base']}_{filename}")


def _ensure_port_free():
    """Fail fast with a friendly message if the port is taken.

    (uvicorn logs bind errors itself and exits, so check first instead of
    relying on an exception from uvicorn.run.)
    """
    s = socket.socket()
    try:
        s.bind((HOST, PORT))
    except OSError as e:
        print(f"[api] could not bind {HOST}:{PORT} ({e}) - "
              "is another copy already running?", flush=True)
        sys.exit(1)
    finally:
        s.close()


if __name__ == "__main__":
    _ensure_port_free()
    gui.get_model()  # warm-load so the first upload starts fast
    print(f"[api] serving on http://{HOST}:{PORT}", flush=True)
    uvicorn.run(api, host=HOST, port=PORT, log_level="warning")
