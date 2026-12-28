#!/usr/bin/env python3
"""
MVSEP-CDX23 REST API backend (localhost only).

Serves the same demixing pipeline as the Gradio GUI (app.py) over HTTP so the
native macOS app can upload videos, poll job progress, and download stems.

Endpoints:
  GET  /api/health
  POST /api/jobs                                  multipart upload (field "file")
  GET  /api/jobs/{job_id}                         includes optional "metrics"
                                                     (null until done) and the
                                                     job dir holds metrics.json
  POST /api/jobs/{job_id}/cancel                  cancel a PENDING (queued)
                                                     job only; running jobs
                                                     get HTTP 409, never a
                                                     fake cancel
  GET  /api/jobs/{job_id}/logs                    last N log lines for the job
                                                     (default 200)
  GET  /api/jobs/{job_id}/stems/{filename}        <stem>.wav (per-model output stems)

Batch queue (Feature 3): jobs are NOT run on per-job threads. Every
created job is appended to a FIFO queue and a single worker thread
runs them one at a time, start to finish (extract -> trim -> demix ->
write). A second upload while one job runs therefore waits in the
queue — it never fails and never demixes concurrently with the first.
The cross-process gui.demix_lock() is still held during the demix
itself, so the Gradio GUI cannot demix concurrently either.

Honest progress (Feature 3): `progress` is stage completion ONLY —
completed stages / planned stages for this job (extracting, trimming
for auditions, demixing, writing). It advances only when a stage
actually finishes and NEVER moves inside a stage whose true fraction
is unknown (the demix itself has no progress callback in either the
in-process CDX23 path or the subprocess runners). Clients must render
a running job as stage name + elapsed seconds, not as a percentage
through the demix. `progress` stays a single 0.0–1.0 number for the
clients that already poll it, and is monotonic per job.

Persistent history + health (Feature 4): jobs are written to jobs.json
inside OUTPUTS_ROOT on creation, completion, error, and cancellation, and
reloaded at startup (see _load_persisted_jobs for the exact reload
semantics — interrupted jobs are NEVER resurrected as running). The
health endpoint additionally reports per-model availability, CDX23
checkpoint presence, disk free space, and backend uptime; every pre-4
health field is kept, new fields are additive only.

Run:  ./start-api.sh
URL:  http://127.0.0.1:7861   (localhost only)
"""
import collections
import hmac
import json
import math
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import uuid
from urllib.parse import urlparse

import numpy as np
import soundfile as sf
import librosa

REPO_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, REPO_DIR)
import app as gui  # reuses extract_audio, get_model, OUTPUT_ROOT, MAX_DURATION_S
import models as model_registry

# Job outputs root. The macOS app points this at its Application Support
# container via UNMIXER_OUTPUTS so demixes persist outside the repo;
# default keeps the historical repo-local outputs/ (used by the Gradio GUI).
OUTPUTS_ROOT = os.environ.get("UNMIXER_OUTPUTS") or gui.OUTPUT_ROOT
os.makedirs(OUTPUTS_ROOT, exist_ok=True)

# Feature 4: persistence + health bookkeeping. _START_TIME is set at
# import (process start); HISTORY_FILE lives inside OUTPUTS_ROOT so a
# job's persisted record and its job dir live and die together.
_START_TIME = time.time()
HISTORY_FILE = os.path.join(OUTPUTS_ROOT, "jobs.json")
# CDX23 checkpoints bundled/copied next to api.py (see bundle-backend.sh).
_EXPECTED_CHECKPOINTS = (
    "97d170e1-dbb4db15.th",
    "97d170e1-a778de4a.th",
    "97d170e1-e41a5468.th",
)

from fastapi import FastAPI, File, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse
import uvicorn

def _env_int(name, default, minimum, maximum=None):
    """Parse an integer environment override, failing startup with a
    clear message when it is not an integer in range (audit batch 4
    round 2, LOW: env validation - a typo'd cap must not surface as
    an unhandled ValueError traceback or be silently ignored)."""
    raw = os.environ.get(name)
    if raw is None or str(raw).strip() == "":
        return default
    try:
        value = int(str(raw).strip())
    except ValueError:
        raise SystemExit(
            f"[api] {name} must be an integer, got {raw!r}; "
            "refusing to start.")
    if value < minimum or (maximum is not None and value > maximum):
        bounds = f">= {minimum}" if maximum is None \
            else f"in {minimum}..{maximum}"
        raise SystemExit(
            f"[api] {name} must be {bounds}, got {value}; "
            "refusing to start.")
    return value


HOST = "127.0.0.1"
# The app launcher may override via env (e.g. testing alongside another copy).
PORT = _env_int("UNMIXER_PORT", 7861, 1, 65535)

# F-3/F-8: per-launch bearer token for the localhost API. The macOS app
# generates a token per launch, passes it to the child via
# UNMIXER_LOCAL_TOKEN, and sends it as `Authorization: Bearer <token>` on
# every request. The token closes both the cross-origin website case (a
# no-cors page cannot know or send it — and the Origin check in the
# middleware below blocks browser POSTs outright) and the
# stray-local-process case; it is also the identity BackendManager
# requires before adopting a running server. When the variable is unset
# (hand-started backend), the API FAILS CLOSED (round 2): the serving
# entry point refuses to start and the middleware answers 503,
# unless UNMIXER_ALLOW_UNAUTHENTICATED=1 explicitly opts into
# unauthenticated dev mode (which logs a loud warning). That mode is bounded
# by two always-on guards: the server binds 127.0.0.1 only (HOST is a
# constant, not configurable), and the middleware rejects any request
# whose Host header is not a loopback name, token or no token (audit
# batch 4, MEDIUM). There is no supported non-loopback bind.
_LOCAL_TOKEN = os.environ.get("UNMIXER_LOCAL_TOKEN") or ""
_LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})


def _allow_unauthenticated():
    """Explicit opt-in to unauthenticated dev mode (audit batch 4
    round 2, MEDIUM: fail-closed token). Read at call time so the
    serving entry point and the middleware can never disagree: with
    no token configured and this not set to 1/true/yes, the API
    refuses to start and the middleware answers 503."""
    return os.environ.get(
        "UNMIXER_ALLOW_UNAUTHENTICATED", "").strip().lower() in (
            "1", "true", "yes")

# Audit batch 4 (H1), tightened in round 2 to the auditor's detailed
# specification: the whitelist is "file" ONLY. Round 1 also allowed
# crypto/data, but no code path in this backend reads encrypted (HLS
# AES) or data: inputs - uploads are plain local media files - so
# both are dropped. -nostdin rides along at every call site so
# ffmpeg can never block on (or consume) the server's stdin.
FFMPEG_PROTOCOL_WHITELIST = "file"

# H1 (round 2): ffprobe format_name allowlist. ffprobe reports a
# comma-separated family (e.g. "mov,mp4,m4a,3gp,3g2,mj2"); EVERY
# token must be a plain media container this app accepts. Anything
# else (a playlist probes as "hls"/"m3u", concat as "concat") is
# rejected at job creation, even wearing a media extension.
_ALLOWED_FORMAT_TOKENS = frozenset({
    "mov", "mp4", "m4a", "3gp", "3g2", "mj2", "matroska", "webm",
    "wav", "mp3", "flac", "ogg", "oga", "opus", "aiff", "aac",
    "avi", "mpeg", "mpegts", "mp2", "wma", "asf", "wmv",
})


def _format_is_allowed(format_name):
    """True when every token of a probed format_name is allowlisted."""
    if not format_name:
        return False
    tokens = [t.strip().lower() for t in str(format_name).split(",")]
    tokens = [t for t in tokens if t]
    return bool(tokens) and all(
        t in _ALLOWED_FORMAT_TOKENS for t in tokens)


def _is_single_component_name(name):
    """True when `name` is exactly one plain path component (audit
    batch 4 round 2, MEDIUM: jobDirName single component). Rejects
    empty names, "." / "..", dotdot prefixes, and any path separator
    or NUL - a name arriving from jobs.json or a synced record must
    never be more than one directory level."""
    if not name or not isinstance(name, str):
        return False
    if name in (".", "..") or name.startswith(".."):
        return False
    if "/" in name or "\\" in name or "\x00" in name:
        return False
    return os.path.basename(name) == name

# Audit batch 4 (H2): unauthenticated service identity, so the macOS
# app can verify a listener on the API port is this backend BEFORE it
# sends the bearer token anywhere (see /api/identity below).
_SERVICE_IDENTITY = "unmixer-backend"

# Audit batch 4 (H3): a job's on-disk footprint is roughly 2-4x its
# upload (upload + extracted WAV + stems). Disk admission therefore
# reserves the expansion factor for the new job AND for every job
# already queued/running, on top of the flat reserve, and the total
# queued upload bytes are capped outright.
_EXPANSION_FACTOR = 4
_MAX_QUEUED_BYTES = _env_int(
    "UNMIXER_MAX_QUEUED_BYTES", 32 * 1024 * 1024 * 1024, 1)

# Audit batch 4 (MEDIUM, subprocess): hard ceiling for an isolated-venv
# model runner subprocess. Matches the 3h duration cap's scale; a
# runner past this is killed, never left running unbounded.
_RUNNER_TIMEOUT_S = _env_int("UNMIXER_RUNNER_TIMEOUT_S", 10800, 1)


def _is_inside_root(path, root):
    """True when `path` resolves to `root` itself or inside it.

    Audit batch 4 (MEDIUM, path traversal): identifiers and paths that
    arrive from jobs.json (or any persisted/supplied record) are never
    trusted — a job_dir of "../../somewhere" must not reach rmtree.
    realpath on both sides collapses ".." and symlinks first.
    """
    if not path:
        return False
    real_root = os.path.realpath(root)
    real = os.path.realpath(path)
    return real == real_root or real.startswith(real_root + os.sep)


def _safe_rmtree(path, root=None):
    """shutil.rmtree that refuses the root itself and anything outside
    it. Returns True when a delete was attempted. Every job-dir delete
    in this module goes through here (audit batch 4, MEDIUM/LOW:
    traversal-to-rmtree and eviction bounds)."""
    root = root or OUTPUTS_ROOT
    if not path or not _is_inside_root(path, root) \
            or os.path.realpath(path) == os.path.realpath(root):
        if path and os.path.isdir(path):
            print(f"[api] refused to delete a path outside the outputs "
                  f"root: {os.path.basename(str(path))}", flush=True)
        return False
    shutil.rmtree(path, ignore_errors=True)
    return True


def _sanitize_log_text(text):
    """One log line, safe to emit: no bearer token, no CR/LF that could
    forge extra log lines (audit batch 4, LOW: log leakage / CRLF)."""
    s = str(text)
    if _LOCAL_TOKEN:
        s = s.replace(_LOCAL_TOKEN, "<redacted>")
    s = re.sub(r"(?i)bearer\s+\S+", "Bearer <redacted>", s)
    return s.replace("\r", " ").replace("\n", " ")


def _sanitize_upload_filename(name):
    """Strip control characters (incl. CR/LF) from an upload filename
    before it is stored, logged, or used in a download header (audit
    batch 4, LOW: CRLF filename)."""
    cleaned = "".join(c for c in str(name or "")
                      if c >= " " and c != "\x7f")
    return cleaned[:200] or "upload"


def _queued_reserved_bytes():
    """Upload bytes already committed to queued/running jobs. Caller
    must hold _jobs_lock (module-level names resolve at call time)."""
    total = 0
    for j in _jobs.values():
        if j.get("status") == "queued" or j.get("status") in _ACTIVE_STAGES:
            try:
                total += os.path.getsize(j.get("upload_path") or "")
            except OSError:
                pass
    return total


def _required_free_bytes(expected_bytes, reserved_bytes):
    """Free bytes a new job needs: the flat reserve plus the expansion
    factor applied to its own expected size and everything already
    queued (audit batch 4, H3)."""
    return _MIN_FREE_BYTES + _EXPANSION_FACTOR * (
        expected_bytes + reserved_bytes)

STEM_NAMES = ("dialog", "music", "effect")

# Feature 1 (job metrics): models whose "music" stem is mix-minus-dialog
# by construction, not a separately separated stem. For these, the
# residual (mix minus sum of stems) is ~0 by construction and is NOT a
# quality signal — the UI must label it as derived, never as a good score.
DERIVED_RESIDUAL_MODEL_IDS = frozenset({"audiosep-speech", "deepfilternet"})

# Feature 2 (time-range audition): tolerance when comparing a requested
# range against a probed/measured source duration, to absorb container
# rounding (e.g. a 10.0s file probing as 9.99s). A range that overshoots
# by more than this is rejected, never silently clamped.
_RANGE_TOLERANCE_S = 0.1


def _parse_range_param(raw, name):
    """Parse one optional audition query param. Empty/absent -> None.

    Typed as str (not float) on purpose: FastAPI would turn a
    non-numeric value into a 422, but the audition contract is HTTP 400
    for every bad input, including non-numeric values.
    """
    if raw is None or str(raw).strip() == "":
        return None
    try:
        value = float(raw)
    except (TypeError, ValueError):
        raise HTTPException(
            400, f"Invalid {name}: {raw!r} is not a number")
    if not math.isfinite(value):
        raise HTTPException(400, f"Invalid {name}: {raw!r} is not finite")
    return value


def _ffprobe_candidates():
    """ffprobe lookup order: next to the ffmpeg app.py resolved, then
    PATH, then the usual Homebrew locations (executables only)."""
    candidates = []
    ffmpeg = getattr(gui, "FFMPEG", None)
    if ffmpeg:
        candidates.append(os.path.join(os.path.dirname(ffmpeg), "ffprobe"))
    found = shutil.which("ffprobe")
    if found:
        candidates.append(found)
    candidates.extend(["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"])
    return [c for c in candidates
            if c and os.path.isfile(c) and os.access(c, os.X_OK)]


def _probe_media_info(path):
    """(duration_seconds, format_name) via ffprobe; each element is
    None when it cannot be determined.

    A None duration does NOT accept the job blindly: _run_job
    re-validates the range against the extracted audio and fails the
    job with an explanatory message, and extraction itself is
    bounded (file-only whitelist, -t cap in app.py).
    """
    for cand in _ffprobe_candidates():
        try:
            proc = subprocess.run(
                [cand, "-protocol_whitelist", FFMPEG_PROTOCOL_WHITELIST,
                 "-nostdin", "-v", "error",
                 "-show_entries", "format=duration,format_name",
                 "-of", "json", path],
                capture_output=True, text=True, timeout=30)
        except Exception:
            continue
        if proc.returncode != 0:
            continue
        try:
            fmt = json.loads(proc.stdout or "{}").get("format") or {}
        except ValueError:
            continue
        duration = None
        try:
            value = float(fmt.get("duration"))
            if math.isfinite(value) and value > 0:
                duration = value
        except (TypeError, ValueError):
            pass
        format_name = fmt.get("format_name") or None
        if duration is not None or format_name is not None:
            return duration, format_name
    return None, None


def _probe_duration_seconds(path):
    """Source duration via ffprobe, or None (see _probe_media_info)."""
    return _probe_media_info(path)[0]


def _probe_format_name(path):
    """Probed container family via ffprobe, or None."""
    return _probe_media_info(path)[1]


def _trim_audio(source_wav, workdir, start, duration):
    """Trim extracted audio with ffmpeg BEFORE demixing.

    The trimmed segment is what gets demixed; the full mixture.wav is
    kept on disk for inspection, but nothing downstream reads it once
    this returns. -ss before -i gives sample-accurate seeking on WAV.
    """
    ffmpeg = getattr(gui, "FFMPEG", None)
    if not ffmpeg:
        raise RuntimeError("ffmpeg was not found on this Mac, cannot trim "
                           "an audition range.")
    trimmed = os.path.join(workdir, "mixture_trimmed.wav")
    cmd = [ffmpeg, "-hide_banner", "-loglevel", "error", "-y",
           "-ss", str(start),
           "-protocol_whitelist", FFMPEG_PROTOCOL_WHITELIST, "-nostdin",
           "-i", source_wav,
           "-t", str(duration), "-ac", "2", "-ar", "44100", trimmed]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=600)
    if proc.returncode != 0 or not os.path.isfile(trimmed):
        lines = (proc.stderr or "").strip().splitlines()
        detail = lines[-1] if lines else f"exit code {proc.returncode}"
        raise RuntimeError(f"ffmpeg could not trim the audition range: {detail}")
    return trimmed


def _rms_and_peak(blocks):
    """RMS / peak over streamed (frames, channels) float blocks."""
    sum_sq = 0.0
    count = 0
    peak = 0.0
    for block in blocks:
        arr = np.asarray(block, dtype=np.float64)
        if arr.size == 0:
            continue
        sum_sq += float(np.sum(arr * arr))
        count += arr.size
        peak = max(peak, float(np.max(np.abs(arr))) if arr.size else 0.0)
    return (math.sqrt(sum_sq / count) if count else 0.0), peak


def _to_channels(block, channels):
    """Broadcast/truncate a block to `channels` columns for residual math."""
    arr = np.asarray(block, dtype=np.float64)
    if arr.ndim == 1:
        arr = arr.reshape(-1, 1)
    if arr.shape[1] == channels:
        return arr
    if arr.shape[1] == 1:
        return np.repeat(arr, channels, axis=1)
    return arr[:, :channels]


def compute_job_metrics(mix_path, stem_paths, model_def, device,
                        runtime_seconds, input_duration):
    """Per-job inspection metrics. No ground truth exists, so there is
    deliberately NO SDR or quality score here — only levels and timing.

    Residual = mix minus sum of stems, truncated to the shortest file,
    computed in streaming blocks so a long job does not need a second
    full copy of the audio in RAM. Returns None only when a file cannot
    be read (caller then leaves metrics absent rather than inventing
    numbers); a sample-rate mismatch makes the residual None, while the
    per-stem levels (which need no alignment) are still reported.
    """
    try:
        stems = {}
        for name in stem_paths:
            if name not in stem_paths:
                continue
            with sf.SoundFile(stem_paths[name]) as f:
                rms, peak = _rms_and_peak(
                    f.blocks(blocksize=65536, dtype="float64", always_2d=False))
                stems[name] = {"rms": rms, "peak": peak}
        residual_rms = None
        with sf.SoundFile(mix_path) as mix_file:
            mix_sr, mix_ch = mix_file.samplerate, mix_file.channels
            stem_files = {}
            try:
                for name, path in stem_paths.items():
                    sf_file = sf.SoundFile(path)
                    if sf_file.samplerate != mix_sr:
                        residual_rms = None
                        break
                    stem_files[name] = sf_file
                else:
                    sum_sq = 0.0
                    count = 0
                    mix_iter = mix_file.blocks(blocksize=65536, dtype="float64",
                                               always_2d=False)
                    stem_iters = {n: f.blocks(blocksize=65536, dtype="float64",
                                              always_2d=False)
                                  for n, f in stem_files.items()}
                    for mix_block in mix_iter:
                        mix_arr = _to_channels(mix_block, mix_ch)
                        summed = np.zeros_like(mix_arr)
                        for name, it in stem_iters.items():
                            try:
                                stem_block = next(it)
                            except StopIteration:
                                stem_block = None
                            if stem_block is None:
                                break
                            summed += _to_channels(stem_block, mix_ch)
                        else:
                            resid = mix_arr - summed
                            sum_sq += float(np.sum(resid * resid))
                            count += resid.size
                            continue
                        break
                    residual_rms = math.sqrt(sum_sq / count) if count else None
            finally:
                for f in stem_files.values():
                    f.close()
        model_id = model_def["id"] if model_def else ""
        return {
            "model_id": model_id,
            "model_name": model_def["name"] if model_def else "",
            "device": device,
            "runtime_seconds": float(runtime_seconds),
            "input_duration_seconds": float(input_duration),
            "stems": stems,
            "residual_rms": residual_rms,
            # True only for the derived-music models above; the UI labels
            # this case "derived, not a quality signal".
            "residual_derived": model_id in DERIVED_RESIDUAL_MODEL_IDS,
        }
    except Exception:
        print(f"[api] metrics failed:\n{traceback.format_exc()}", flush=True)
        return None

# Audit batch 4 round 2 (MEDIUM, docs off): the interactive docs and
# the OpenAPI schema are disabled - this is a local single-client API,
# and an unauthenticated schema page only maps the attack surface
# for a stray local process.
api = FastAPI(title="MVSEP-CDX23 API", docs_url=None, redoc_url=None,
              openapi_url=None)

@api.middleware("http")
async def _local_auth_middleware(request: Request, call_next):
    """Require the per-launch token (when configured) and reject
    cross-origin browser requests. Non-browser clients send no Origin
    and are unaffected by the Origin check; they still need the token
    when one is configured. A custom Authorization header also forces a
    CORS preflight, which this API never answers — so a malicious page
    cannot even reach the token check cross-origin."""
    # Audit batch 4 (MEDIUM, Host check): the Host header must name a
    # loopback host. This is the DNS-rebinding guard: a malicious page
    # can point its own hostname at 127.0.0.1, but the browser then
    # sends that hostname in Host, and it is rejected here — whether or
    # not a token is configured. (Previously the token was the only
    # guard, and it is optional; with no token set there was no Host
    # check at all.)
    host_header = request.headers.get("host") or ""
    if host_header.startswith("["):
        host_name = host_header[1:].split("]", 1)[0].lower()
    else:
        host_name = host_header.split(":", 1)[0].lower()
    if host_name not in _LOOPBACK_HOSTS:
        return JSONResponse(
            {"detail": "Host is not allowed."}, status_code=403)
    origin = request.headers.get("origin")
    if origin:
        try:
            host = urlparse(origin).hostname
        except Exception:
            host = None
        if host not in _LOOPBACK_HOSTS:
            return JSONResponse(
                {"detail": "Cross-origin requests are not allowed."},
                status_code=403)
    # Audit batch 4 (H2): the identity probe is answered WITHOUT the
    # token, so a client can verify this listener is the unMixer
    # backend before sending the token to it. It returns no job data.
    if request.url.path == "/api/identity":
        return await call_next(request)
    # Audit batch 4 round 2 (MEDIUM, fail-closed token): with no token
    # configured and no explicit UNMIXER_ALLOW_UNAUTHENTICATED opt-in,
    # every other route answers 503 - the __main__ entry point refuses
    # to start in this state, and this is the same rule for anyone
    # who mounts the app programmatically.
    if not _LOCAL_TOKEN and not _allow_unauthenticated():
        return JSONResponse(
            {"detail": "Backend authentication is not configured."},
            status_code=503)
    if _LOCAL_TOKEN:
        auth = request.headers.get("authorization") or ""
        if not hmac.compare_digest(auth, f"Bearer {_LOCAL_TOKEN}"):
            return JSONResponse(
                {"detail": "Missing or invalid local token."},
                status_code=401)
    return await call_next(request)


_jobs = {}
_jobs_lock = threading.Lock()
_MAX_JOBS = 200  # bound the in-memory registry; job dirs on disk are kept

# F-4: upload/retention bounds (all overridable via env). The 4 GiB cap
# covers the 3h duration cap's worst case (3h lossless stereo is ~1.9 GiB)
# with headroom for video containers; the 1 GiB reserve keeps the disk
# from filling mid-job (a job's footprint is ~2-4x the upload: upload +
# extracted wav + stems).
_MAX_UPLOAD_BYTES = _env_int(
    "UNMIXER_MAX_UPLOAD_BYTES", 4 * 1024 * 1024 * 1024, 1)
_MAX_QUEUE = _env_int("UNMIXER_MAX_QUEUE", 50, 1)
_JOB_RETENTION_DAYS = _env_int("UNMIXER_JOB_RETENTION_DAYS", 7, 0)
_MIN_FREE_BYTES = _env_int(
    "UNMIXER_MIN_FREE_BYTES", 1024 * 1024 * 1024, 0)
# Audit batch 4 round 2 (LOW, evict terminal only): retention and
# registry eviction may only ever remove jobs in these states.
_TERMINAL_STATUSES = ("done", "error", "cancelled")


class _UploadTooLarge(Exception):
    """Raised inside the upload loop when the streamed cap is passed."""

# Feature 3: the serial batch queue. _queue holds ids of jobs that are
# still waiting (in submission order); the worker pops the head and
# runs it to completion before taking the next. A job is removed from
# _queue the moment the worker claims it, so a running job never
# appears in a queue position. _log_lock is separate from _jobs_lock
# so logging can happen from any thread without lock-ordering issues.
_queue = []
_worker_started = False
_log_lock = threading.Lock()
_LOG_RING_MAX = 500  # lines kept in memory per job; the endpoint serves
_LOG_ENDPOINT_DEFAULT = 200  # the last N of them by default
_ACTIVE_STAGES = ("extracting", "trimming", "demixing", "writing")


def _log(job, line):
    """Append one timestamped line to a job's log.

    Kept in the in-memory ring (last _LOG_RING_MAX lines) AND appended
    to job.log in the job dir, so the tail survives even if the caller
    only reads the file. Best-effort on the file: a logging failure
    must never fail a demix. Only logging — never changes what a job
    computes or writes as stems.
    """
    entry = f"{time.strftime('%H:%M:%S')} {_sanitize_log_text(line)}"
    with _log_lock:
        ring = job.get("log_lines")
        if ring is None:
            ring = job["log_lines"] = collections.deque(maxlen=_LOG_RING_MAX)
        ring.append(entry)
        job_dir = job.get("job_dir")
        if job_dir:
            try:
                with open(os.path.join(job_dir, "job.log"), "a") as f:
                    f.write(entry + "\n")
            except Exception:
                pass
    print(f"[api] job log: {entry}", flush=True)


def _set_stage(job, status, message, progress):
    """One atomic stage transition: status + stage + progress + message,
    plus a log line. progress here is stage completion (see module
    docstring), never a within-stage fraction."""
    with _jobs_lock:
        job["status"] = status
        job["stage"] = status
        job["progress"] = progress
        job["message"] = message
    _log(job, f"[{status}] {message}")
    # Feature 4: persist the stage transition too, so a job killed
    # mid-demix reloads as "was demixing", not with its stale
    # creation-time "queued" state. Stage transitions are few per job,
    # so this write is cheap; it runs after the lock is released.
    _persist_jobs()


def _queue_position_locked(job_id):
    """1-based queue position for a WAITING job, or None.

    Position counts the running job as #1, so with one job running and
    one waiting, the waiting job is "Queued #2" — its place in the
    whole pipeline, not just among the waiting. Running/done/error/
    cancelled jobs have no queue position (None).
    """
    try:
        idx = _queue.index(job_id)
    except ValueError:
        return None
    running = sum(1 for j in _jobs.values()
                  if j.get("status") in _ACTIVE_STAGES)
    return running + idx + 1


def _elapsed_seconds(job):
    """Live elapsed seconds for a running job; for a finished job the
    Feature 1 metrics runtime is authoritative (see _job_view), so this
    is only the running-job figure. Queued jobs (never started) are 0.
    """
    started = job.get("started_at")
    if not started:
        return 0.0
    end = job.get("completed_at") or time.time()
    return max(0.0, end - started)


# ---------------------------------------------------------------------------
# Feature 4: persistent job history (jobs.json in OUTPUTS_ROOT)
# ---------------------------------------------------------------------------
# The file mirrors the in-memory registry (newest jobs, bounded by
# _MAX_JOBS): it is rewritten atomically (temp file + os.replace) on
# creation, every stage transition, completion, error, and cancellation
# — never only at
# shutdown, so a crash loses at most the in-flight stage transition.
# Reload semantics (honest, and the reason interrupted jobs are safe):
#   * The job dir must still exist, otherwise the record is skipped
#     silently — a persisted record must never serve stem URLs for a
#     deleted dir. (Feature 3 deletes the dir for failed/cancelled jobs,
#     so those records are normally skipped on reload; done jobs, whose
#     dirs are kept, are the ones that reliably come back.)
#   * done/error/cancelled records come back as-is, with metrics, model,
#     and audition range intact, and stems filtered to files that still
#     exist on disk.
#   * queued/running records (queued, extracting, trimming, demixing,
#     writing) CANNOT be resumed mid-demix: they are restored as
#     CANCELLED with an explicit "backend restarted" message. They are
#     never resurrected as running (no worker runs them) and never
#     silently re-queued for a second demix — the user must resubmit.
#   * Nothing is re-queued on reload: _queue starts empty.
# A corrupt or missing jobs.json starts with an empty registry and a
# stdout warning; it never prevents the backend from starting.


def _snapshot_locked(job_id, job):
    """JSON-safe copy of one job. log_lines (a deque) and the _claimed
    flag are runtime-only and deliberately excluded."""
    return {
        "job_id": job_id,
        "filename": job.get("filename", ""),
        "model_id": job.get("model_id", model_registry.DEFAULT_MODEL_ID),
        "base": job.get("base", "upload"),
        "job_dir": job.get("job_dir", ""),
        "upload_path": job.get("upload_path", ""),
        "status": job.get("status", "queued"),
        "stage": job.get("stage", job.get("status", "queued")),
        "progress": job.get("progress", 0.0),
        "message": job.get("message", ""),
        "stems": dict(job.get("stems") or {}),
        "started_at": job.get("started_at"),
        "completed_at": job.get("completed_at"),
        "created_at": job.get("created_at"),
        "duration": job.get("duration", 0.0),
        "start_seconds": job.get("start_seconds", 0.0),
        "duration_seconds": job.get("duration_seconds"),
        "source_duration_seconds": job.get("source_duration_seconds"),
        "is_audition": job.get("is_audition", False),
        "metrics": job.get("metrics"),
    }


def _write_history_file_locked():
    """Rewrite jobs.json from _jobs. Caller must hold _jobs_lock."""
    try:
        records = [_snapshot_locked(jid, j) for jid, j in _jobs.items()]
        tmp = HISTORY_FILE + ".tmp"
        with open(tmp, "w") as f:
            json.dump({"jobs": records}, f, indent=2)
        os.replace(tmp, HISTORY_FILE)
    except Exception:
        print(f"[api] could not persist jobs.json:\n{traceback.format_exc()}",
              flush=True)


def _persist_jobs():
    """Persist from outside _jobs_lock (acquires it)."""
    with _jobs_lock:
        _write_history_file_locked()


def _load_persisted_jobs():
    """Reload jobs.json into _jobs at startup. See the header comment
    above for the exact semantics; returns (restored, skipped, cancelled)."""
    if not os.path.isfile(HISTORY_FILE):
        return (0, 0, 0)
    try:
        with open(HISTORY_FILE) as f:
            data = json.load(f)
        records = data.get("jobs", []) if isinstance(data, dict) else []
    except Exception:
        print(f"[api] WARNING: jobs.json unreadable, starting with empty "
              f"history:\n{traceback.format_exc()}", flush=True)
        return (0, 0, 0)
    restored = skipped = interrupted = 0
    with _jobs_lock:
        for rec in records:
            if not isinstance(rec, dict):
                continue
            job_id = rec.get("job_id")
            job_dir = rec.get("job_dir") or ""
            if not job_id or not job_dir or not os.path.isdir(job_dir):
                skipped += 1
                continue
            # Audit batch 4 (MEDIUM): a persisted job_dir outside the
            # outputs root is traversal, not history — its record is
            # skipped, so no later rmtree (prune/fail/cancel) can ever
            # be aimed outside the root by a crafted jobs.json.
            if not _is_inside_root(job_dir, OUTPUTS_ROOT):
                skipped += 1
                continue
            # Audit batch 4 round 2 (MEDIUM, jobDirName single
            # component): the persisted dir's final component must be
            # one plain name - a multi-level or dotdot-shaped tail is
            # not a job dir this backend created.
            if not _is_single_component_name(os.path.basename(job_dir)):
                skipped += 1
                continue
            status = rec.get("status", "queued")
            stems = {}
            if status == "done":
                for name, path in (rec.get("stems") or {}).items():
                    if path and os.path.isfile(path) \
                            and _is_inside_root(path, job_dir):
                        stems[name] = path
            metrics = rec.get("metrics")
            if status == "done" and metrics is None:
                # Pre-persist metrics fallback: a done job dir still
                # carries metrics.json from Feature 1.
                try:
                    with open(os.path.join(job_dir, "metrics.json")) as f:
                        mj = json.load(f)
                    metrics = {k: v for k, v in mj.items()
                               if k not in ("job_id", "filename",
                                            "start_seconds",
                                            "duration_seconds",
                                            "source_duration_seconds",
                                            "is_audition")}
                except Exception:
                    metrics = None
            was_interrupted = False
            if status in ("queued",) + _ACTIVE_STAGES:
                # Interrupted by a restart: cancelled, never resumed.
                old = status
                was_interrupted = True
                status = "cancelled"
                message = (f"Cancelled: the backend restarted while this job "
                           f"was {old}. It was not resumed and was not "
                           f"re-queued — resubmit to run it again.")
                interrupted += 1
                completed_at = time.time()
                progress = 0.0
            else:
                message = rec.get("message", "")
                completed_at = rec.get("completed_at")
                progress = rec.get("progress", 0.0)
            created_at = rec.get("created_at")
            if created_at is None:
                try:
                    created_at = os.path.getmtime(job_dir)
                except Exception:
                    created_at = time.time()
            upload_path = rec.get("upload_path") or ""
            if not upload_path or not os.path.isfile(upload_path):
                found = [os.path.join(job_dir, n)
                         for n in os.listdir(job_dir)
                         if n.startswith("upload.")]
                upload_path = found[0] if found else upload_path
            job = {
                "filename": rec.get("filename", ""),
                "model_id": rec.get("model_id",
                                   model_registry.DEFAULT_MODEL_ID),
                "base": rec.get("base", "upload"),
                "job_dir": job_dir,
                "upload_path": upload_path,
                "status": status,
                "stage": status,
                "progress": progress,
                "message": message,
                "stems": stems,
                "started_at": rec.get("started_at"),
                "completed_at": completed_at,
                "created_at": created_at,
                "duration": rec.get("duration", 0.0),
                "start_seconds": rec.get("start_seconds", 0.0),
                "duration_seconds": rec.get("duration_seconds"),
                "source_duration_seconds": rec.get(
                    "source_duration_seconds"),
                "is_audition": rec.get("is_audition", False),
                "metrics": metrics,
                "log_lines": collections.deque(maxlen=_LOG_RING_MAX),
            }
            if was_interrupted:
                job["log_lines"].append(
                    f"{time.strftime('%H:%M:%S')} {message}")
            _jobs[job_id] = job
            restored += 1
    if restored or skipped or interrupted:
        print(f"[api] restored {restored} persisted job(s) "
              f"({interrupted} interrupted -> cancelled, "
              f"{skipped} skipped: job dir gone)", flush=True)
    return (restored, skipped, interrupted)


def _job_view(job_id, job):
    model = model_registry.get_model_def(job.get("model_id", model_registry.DEFAULT_MODEL_ID))
    # Feature 3: elapsed. A completed job reports the Feature 1 metrics
    # runtime (measured inside _run_job) rather than a second, slightly
    # different clock figure — one runtime number, not two. A running
    # job reports live elapsed from its start; a queued job reports 0.
    if job["status"] == "done" and job.get("metrics") \
            and job["metrics"].get("runtime_seconds") is not None:
        elapsed = float(job["metrics"]["runtime_seconds"])
    else:
        elapsed = _elapsed_seconds(job)
    return {
        "job_id": job_id,
        "created_at": job.get("created_at"),
        "filename": job["filename"],
        "model_id": job.get("model_id", model_registry.DEFAULT_MODEL_ID),
        "model_name": model["name"] if model else job.get("model_id", ""),
        # F-6: the job dir name only — the client joins it onto its own
        # outputs root (see JobStatus.jobDirURL). The absolute server
        # path is never sent over the API.
        "job_dir_name": os.path.basename(job["job_dir"]),
        "status": job["status"],          # queued|extracting|trimming|demixing|writing|done|error|cancelled
        "stage": job.get("stage", job["status"]),
        "progress": job["progress"],      # stage completion only (see module docstring), 0.0 - 1.0
        "message": job["message"],
        "duration": job.get("duration", 0.0),
        # Feature 3: queue position (int, waiting jobs only) and live
        # elapsed seconds (running jobs; done jobs reuse metrics
        # runtime above). Both are optional additions — old clients
        # that ignore unknown fields see exactly the old view.
        "queue_position": _queue_position_locked(job_id)
        if job["status"] == "queued" else None,
        "elapsed_seconds": elapsed,
        # Feature 2: the requested/demixed range. start_seconds is 0.0
        # and duration_seconds is the full length for a full-length job;
        # is_audition is true only when the range is narrower than the
        # full source (finalised in _run_job once the source duration
        # is known; before extraction it is a provisional "a range was
        # requested" flag). source_duration_seconds is null until the
        # audio has been extracted.
        "start_seconds": job.get("start_seconds", 0.0),
        "duration_seconds": job.get("duration_seconds")
        if job.get("duration_seconds") is not None
        else job.get("duration", 0.0),
        "source_duration_seconds": job.get("source_duration_seconds"),
        "is_audition": job.get("is_audition", False),
        # Feature 1: None until the job completes (older/in-flight jobs);
        # new clients treat a missing/null metrics field as "not measured".
        "metrics": job.get("metrics"),
        "stems": [
            {"name": name, "url": f"/api/jobs/{job_id}/stems/{name}.wav"}
            for name in ((model.get("output_stems") if model else None)
                         or list(job["stems"].keys()))
            if name in job["stems"]
        ],
    }


def _fail(job_id, job, message):
    # A cancelled job is terminal too: a failure arriving after a
    # cancel must not resurrect it as "error".
    with _jobs_lock:
        if job.get("status") == "cancelled":
            return
        job["status"] = "error"
        job["stage"] = "error"
        job["progress"] = 0.0
        job["message"] = message
        job["completed_at"] = time.time()
    _log(job, f"[error] {message}")
    print(f"[api] job {job_id} failed: {message}", flush=True)
    _safe_rmtree(job["job_dir"])
    _persist_jobs()


def _worker_loop():
    """The single batch worker: FIFO, one job at a time, forever.

    Pops the queue head under _jobs_lock and claims it there, so the
    cancel endpoint (which also holds _jobs_lock) can never cancel a
    job the worker has already claimed — it gets HTTP 409 instead.
    A claimed job whose status somehow became cancelled is skipped.
    """
    while True:
        with _jobs_lock:
            job_id = None
            job = None
            while _queue:
                candidate = _queue.pop(0)
                cand_job = _jobs.get(candidate)
                if cand_job is None or cand_job.get("status") == "cancelled":
                    continue
                job_id, job = candidate, cand_job
                job["_claimed"] = True
                if not job.get("started_at"):
                    job["started_at"] = time.time()
                break
        if job is None:
            time.sleep(0.25)
            continue
        _run_job(job_id, job)


def _ensure_worker():
    global _worker_started
    with _jobs_lock:
        if _worker_started:
            return
        _worker_started = True
    threading.Thread(target=_worker_loop, daemon=True).start()


def _prune_old_jobs():
    """Delete terminal-job dirs older than _JOB_RETENTION_DAYS and drop them
    from the registry + history. Runs at startup and after each job
    finishes; never touches queued/running jobs. Only registry-tracked
    dirs are pruned — orphaned dirs (e.g. from a crash before the
    registry was persisted) are left alone, since OUTPUTS_ROOT is shared
    with the Gradio GUI and a sweep could delete files that aren't ours."""
    cutoff = time.time() - _JOB_RETENTION_DAYS * 86400
    with _jobs_lock:
        stale = [jid for jid, job in _jobs.items()
                 if job.get("status") in _TERMINAL_STATUSES
                 and (job.get("completed_at")
                      or job.get("created_at") or 0) < cutoff]
        for jid in stale:
            job = _jobs.pop(jid, None)
            if job:
                _safe_rmtree(job.get("job_dir", ""))
        if stale:
            _write_history_file_locked()
            print(f"[api] pruned {len(stale)} job(s) older than "
                  f"{_JOB_RETENTION_DAYS} days", flush=True)


def _run_job(job_id, job):
    t_start = time.time()
    job_dir = job["job_dir"]
    try:
        with _jobs_lock:
            if job.get("status") == "cancelled":
                return
        _set_stage(job, "extracting",
                   "Extracting audio track with ffmpeg...", 0.0)
        try:
            wav_path = gui.extract_audio(job["upload_path"], job_dir)
        except Exception as e:  # gui raises gradio gr.Error; normalize to plain text
            raise RuntimeError(str(e))
        try:
            source_dur = sf.info(wav_path).duration
        except Exception:
            raise RuntimeError("Could not read the extracted audio - the upload may be corrupt.")
        with _jobs_lock:
            job["source_duration_seconds"] = source_dur
        if source_dur < 1:
            raise RuntimeError("Extracted audio is shorter than 1 second - nothing to demix.")
        if source_dur > gui.MAX_DURATION_S:
            raise RuntimeError(
                f"Audio is {source_dur / 3600:.1f}h long; this tool caps at 3h to avoid "
                "running out of memory. Split it first, e.g.: "
                "ffmpeg -i input.mp4 -ss 0 -t 10800 -c copy part1.mp4"
            )
        # Feature 2: resolve + re-validate the range against the real
        # source duration (the create-time ffprobe check is a fast
        # pre-check; this is authoritative, for uploads ffprobe could
        # not measure). A trimmed segment shorter than 1s is fine here:
        # the <1s floor above applies to the source, not the audition.
        start = float(job.get("start_seconds") or 0.0)
        requested = job.get("duration_seconds")
        effective = float(requested) if requested is not None else source_dur - start
        if start < 0 or effective <= 0 or start >= source_dur \
                or start + effective > source_dur + _RANGE_TOLERANCE_S:
            raise RuntimeError(
                f"Audition range {start}s + {effective}s lies outside the "
                f"source ({source_dur:.1f}s) - start must be >= 0, duration "
                f"> 0, and the range must end at or before the source end.")
        is_audition = start > 0.001 or effective < source_dur - 0.05
        with _jobs_lock:
            job["start_seconds"] = start
            job["is_audition"] = is_audition
        # Feature 3: planned stages for the progress fraction. A full
        # job runs extracting -> demixing -> writing (3); an audition
        # adds trimming (4). progress advances only at these stage
        # boundaries — it never moves inside the demix itself.
        n_stages = 4 if is_audition else 3
        if is_audition:
            _set_stage(job, "trimming",
                       f"Trimming {start:.1f}s–{start + effective:.1f}s "
                       f"of {source_dur:.1f}s with ffmpeg, then demixing…",
                       1 / n_stages)
            wav_path = _trim_audio(wav_path, job_dir, start, effective)
            try:
                dur = sf.info(wav_path).duration
            except Exception:
                raise RuntimeError("Could not read the trimmed audio.")
            # The trimmed segment — not the full file — is what gets
            # demixed, measured, and reported from here on.
            with _jobs_lock:
                job["duration"] = dur
                job["duration_seconds"] = dur
        else:
            dur = source_dur
            with _jobs_lock:
                job["duration"] = dur
                job["duration_seconds"] = dur

        model_def = model_registry.get_model_def(
            job.get("model_id", model_registry.DEFAULT_MODEL_ID))
        if model_def is None:
            raise RuntimeError(f"Unknown model: {job.get('model_id')}")
        if not model_def["available"]:
            raise RuntimeError(
                f"Model {model_def['name']} is not connected yet "
                "(its runner is missing on this machine).")

        # Feature 3: no more "waiting for the demixer" pseudo-stage.
        # The worker IS the serialisation for API jobs; the file lock
        # below only serialises against the separate Gradio GUI process.
        # progress here = extraction (+trim) complete, demix not yet
        # started — it stays at this value for the whole demix, because
        # neither demix path reports a within-stage fraction. The live
        # signal during the demix is the stage name + elapsed seconds.
        _set_stage(job, "demixing",
                   f"Demixing {dur:.1f}s of audio with {model_def['name']}...",
                   (2 if is_audition else 1) / n_stages)
        with gui.demix_lock():
            _log(job, "demix lock acquired; starting model run")
            stems = {}
            if model_def["type"] == "cdx23":
                model = gui.get_model(
                    high_quality=model_def["high_quality"],
                    shifts=model_def["shifts"], overlap=model_def["overlap"])
                _log(job, f"model {model_def['name']} ready on {model.device}")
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
                # Feature 3 logging only: the runner's full stdout/stderr
                # go to model_out/runner.log in the job dir and the last
                # lines go to the job log. Runner args, inputs and stem
                # outputs are unchanged.
                run_dir = os.path.join(job_dir, "model_out")
                os.makedirs(run_dir, exist_ok=True)
                # Audit batch 4 (MEDIUM, subprocess): bounded handling —
                # the runner's output streams to runner.log on disk
                # (never an unbounded in-memory capture), the run has a
                # hard timeout (the process group is killed when it
                # expires), and only the last 64 KiB are read back for
                # the job log tail.
                log_path = os.path.join(run_dir, "runner.log")
                # Audit batch 4 round 2 (MEDIUM, kill group): the
                # runner starts in its own session so a timeout kills
                # the whole process GROUP - a plain timeout kills
                # only the direct child, and a runner that spawned
                # children would leave them running.
                with open(log_path, "wb") as log_fh:
                    proc = subprocess.Popen(
                        [model_def["python"], model_def["runner"],
                         "--input", wav_path, "--out", run_dir],
                        stdout=log_fh, stderr=subprocess.STDOUT,
                        start_new_session=True)
                    try:
                        returncode = proc.wait(timeout=_RUNNER_TIMEOUT_S)
                    except subprocess.TimeoutExpired:
                        try:
                            os.killpg(os.getpgid(proc.pid),
                                      signal.SIGKILL)
                        except (ProcessLookupError, PermissionError):
                            proc.kill()
                        proc.wait()
                        raise RuntimeError(
                            f"{model_def['name']} timed out after "
                            f"{_RUNNER_TIMEOUT_S}s and was stopped.")
                output_tail = ""
                try:
                    with open(log_path, "rb") as f:
                        f.seek(0, os.SEEK_END)
                        size = f.tell()
                        f.seek(max(0, size - 65536))
                        output_tail = f.read().decode("utf-8", "replace")
                except OSError:
                    pass
                tail = output_tail.strip().splitlines()[-20:]
                for line in tail:
                    _log(job, f"[runner] {line}")
                if returncode != 0:
                    # LOW (round 2, generic errors): the runner's raw
                    # output stays in the job log (above); the
                    # client-facing message names no internals.
                    raise RuntimeError(
                        f"{model_def['name']} failed; see the job log "
                        "for details.")
                for stem in model_def.get("output_stems", STEM_NAMES):
                    src = os.path.join(run_dir, f"{stem}.wav")
                    if not os.path.isfile(src):
                        raise RuntimeError(
                            f"{model_def['name']} produced no {stem}.wav")
                    out = os.path.join(job_dir, f"{job['base']}_{stem}.wav")
                    shutil.copyfile(src, out)
                    stems[stem] = out
                device = "subprocess"
            _log(job, f"demix finished; stems: {', '.join(sorted(stems))}")

        _set_stage(job, "writing", "Writing stems and measuring levels...",
                   (3 if is_audition else 2) / n_stages)

        elapsed = time.time() - t_start
        # Feature 1: metrics + metrics.json, written before the job is
        # marked done so a client polling the job view never sees done
        # without metrics. Failures here leave metrics absent, never fake.
        metrics = compute_job_metrics(
            wav_path, stems, model_def, device, elapsed, dur)
        if metrics is not None:
            job["metrics"] = metrics
            try:
                with open(os.path.join(job_dir, "metrics.json"), "w") as f:
                    # Feature 2: the range rides along in metrics.json so
                    # the Library (which reads this file, not the live
                    # job view) can badge audition jobs too. metrics
                    # themselves are computed over the trimmed segment:
                    # compute_job_metrics received the trimmed wav_path.
                    json.dump({"job_id": job_id, "filename": job["filename"],
                               "start_seconds": job.get("start_seconds", 0.0),
                               "duration_seconds": job.get("duration_seconds", dur),
                               "source_duration_seconds": job.get(
                                   "source_duration_seconds"),
                               "is_audition": job.get("is_audition", False),
                               **metrics}, f, indent=2)
            except Exception:
                print(f"[api] could not write metrics.json:\n"
                      f"{traceback.format_exc()}", flush=True)
        with _jobs_lock:
            job["stems"] = stems
            job["status"] = "done"
            job["stage"] = "done"
            job["progress"] = 1.0
            job["completed_at"] = time.time()
            range_note = ""
            if job.get("is_audition"):
                range_note = (f" (audition "
                              f"{job.get('start_seconds', 0.0):.1f}s–"
                              f"{job.get('start_seconds', 0.0) + dur:.1f}s of "
                              f"{job.get('source_duration_seconds', dur):.1f}s)")
            job["message"] = (
                f"Done in {elapsed:.0f}s - demixed {dur:.1f}s of audio "
                f"with {model_def['name']} on {device}.{range_note}"
            )
            _write_history_file_locked()
        _log(job, f"[done] {job['message']}")
        print(f"[api] job {job_id} done in {elapsed:.1f}s", flush=True)
        _prune_old_jobs()
    except Exception as e:
        print(f"[api] job {job_id} ERROR:\n{traceback.format_exc()}", flush=True)
        _fail(job_id, job, f"Demixing failed: {e}")


def _disk_info(path):
    """free/total bytes for the volume holding `path`, or Nones when
    the volume cannot be stat'ed. Measured, never invented."""
    # F-6: no absolute path in the response — the caller asked for
    # free/total bytes, not where the volume lives.
    try:
        usage = shutil.disk_usage(path)
        return {"free_bytes": usage.free,
                "total_bytes": usage.total, "used_bytes": usage.used}
    except Exception:
        return {"free_bytes": None,
                "total_bytes": None, "used_bytes": None}


def _model_health():
    """Per-model availability reusing the registry in models.py (no
    duplicated availability logic): subprocess models report whether
    run.py and the venv python actually exist; CDX23 models report
    checkpoint presence from the models/ dir next to api.py."""
    ckpt_dir = os.path.join(REPO_DIR, "models")
    present = []
    if os.path.isdir(ckpt_dir):
        present = sorted(n for n in os.listdir(ckpt_dir)
                         if n.endswith(".th"))
    out = []
    for m in model_registry.MODELS:
        entry = {"id": m["id"], "name": m["name"],
                 "type": m["type"], "available": bool(m["available"])}
        if m["type"] == "subprocess":
            entry["runner_exists"] = os.path.isfile(m["runner"])
            entry["venv_python_exists"] = os.path.isfile(m["python"])
        else:
            entry["checkpoints_present"] = present
            entry["checkpoints_missing"] = [n for n in
                                            _EXPECTED_CHECKPOINTS
                                            if n not in present]
        out.append(entry)
    return out, ckpt_dir, present


@api.get("/api/identity")
def identity():
    """Unauthenticated service identity (audit batch 4, H2).

    Returns only that this listener is the unMixer backend — no job
    data, no token. BackendManager checks this BEFORE sending the
    bearer token, so a squatter on the port never receives the token.
    Still behind the middleware's Host and Origin checks above.
    """
    return {"ok": True, "service": _SERVICE_IDENTITY}


@api.get("/api/health")
def health():
    """Pre-Feature-4 field `ok` is kept verbatim; everything else is
    additive. All health figures are measured at request time: model
    files are stat'ed, disk is queried, uptime is process age."""
    models_health, ckpt_dir, present = _model_health()
    outputs_disk = _disk_info(OUTPUTS_ROOT)
    system_disk = _disk_info("/")
    with _jobs_lock:
        by_status = {}
        for j in _jobs.values():
            by_status[j.get("status", "?")] = \
                by_status.get(j.get("status", "?"), 0) + 1
        queue_depth = len(_queue)
        job_count = len(_jobs)
    return {
        "ok": True,
        # Feature 4, all measured at request time:
        "uptime_seconds": time.time() - _START_TIME,
        "disk_free_bytes": outputs_disk["free_bytes"],
        "disk_free_bytes_system": system_disk["free_bytes"],
        "disk": {"outputs": outputs_disk, "system": system_disk},
        "models": models_health,
        "checkpoints": {
            "present": present,
            "missing": [n for n in _EXPECTED_CHECKPOINTS
                        if n not in present],
        },
        "jobs": {"total": job_count, "by_status": by_status},
        "queue_depth": queue_depth,
    }


# Feature 4: reload persisted history before serving any request.
# This runs at import, so a fresh process serves restored jobs from its
# very first request; the worker thread itself only starts on the first
# new job (see _ensure_worker), and restored jobs are never queued.
_load_persisted_jobs()
_prune_old_jobs()


@api.get("/api/jobs")
def list_jobs():
    """All jobs in the registry, newest first. This is what the app's
    History view reads — including jobs restored from jobs.json after
    a backend restart. Individual polling still uses /api/jobs/{id}."""
    with _jobs_lock:
        items = sorted(_jobs.items(),
                       key=lambda kv: kv[1].get("created_at") or 0,
                       reverse=True)
        views = [_job_view(jid, job) for jid, job in items]
    return {"jobs": views, "count": len(views)}


@api.get("/api/models")
def list_models():
    return {"models": model_registry.public_models()}


@api.post("/api/jobs")
async def create_job(request: Request, file: UploadFile = File(...), model: str = model_registry.DEFAULT_MODEL_ID,
                     start_seconds: str | None = None, duration_seconds: str | None = None):
    """Create a demix job. Audition params are optional query params,
    matching the existing `model` convention; absent = full source.

    Feature 2 validation (all HTTP 400, before any demixing starts):
    start >= 0, duration > 0, non-numeric rejected, and — when ffprobe
    can measure the upload — the range must lie within the source.
    When ffprobe cannot measure it, the range is re-checked in _run_job
    against the extracted audio and the job fails with a message.
    """
    model_def = model_registry.get_model_def(model)
    if model_def is None:
        raise HTTPException(400, f"Unknown model: {model}")
    if not model_def["available"]:
        raise HTTPException(400, f"Model {model_def['name']} is not connected yet")
    start = _parse_range_param(start_seconds, "start_seconds")
    duration = _parse_range_param(duration_seconds, "duration_seconds")
    if start is not None and start < 0:
        raise HTTPException(400, "start_seconds must be >= 0")
    if duration is not None and duration <= 0:
        raise HTTPException(400, "duration_seconds must be > 0")
    # F-4: fail fast when the batch queue is full, before writing any
    # bytes to disk. The enqueue-time check below is authoritative (two
    # concurrent uploads can both pass this one).
    with _jobs_lock:
        if len(_queue) >= _MAX_QUEUE:
            raise HTTPException(
                503, f"Job queue is full ({_MAX_QUEUE} waiting); try again later.")
    # F-4: reject an over-cap upload before writing it, and refuse to
    # start a job the disk cannot hold. An unknown-length upload must
    # have headroom for the worst case (the full cap).
    content_length = request.headers.get("content-length")
    try:
        expected_bytes = int(content_length) if content_length else None
    except ValueError:
        expected_bytes = None
    if expected_bytes is not None and expected_bytes > _MAX_UPLOAD_BYTES:
        raise HTTPException(
            413, f"Upload exceeds the {_MAX_UPLOAD_BYTES}-byte limit.")
    # Audit batch 4 (H3): admission is queue-aware. A job's footprint
    # is ~2-4x its upload, and jobs already queued/running will expand
    # too — the old check reserved only the flat 1 GiB and the new
    # upload's own bytes, so a queue of large uploads could fill the
    # disk mid-extraction even though every single check passed.
    free_bytes = shutil.disk_usage(OUTPUTS_ROOT).free
    expected = expected_bytes if expected_bytes is not None \
        else _MAX_UPLOAD_BYTES
    with _jobs_lock:
        reserved_bytes = _queued_reserved_bytes()
    if reserved_bytes + expected > _MAX_QUEUED_BYTES:
        raise HTTPException(
            507, f"Queued jobs already hold {reserved_bytes} bytes of "
                 f"uploads; the queued-bytes cap is {_MAX_QUEUED_BYTES}.")
    need_bytes = _required_free_bytes(expected, reserved_bytes)
    if free_bytes < need_bytes:
        raise HTTPException(
            507, f"Not enough free disk space for this upload: it can "
                 f"expand to about {_EXPANSION_FACTOR}x its size and "
                 f"queued jobs reserve {reserved_bytes} bytes, so "
                 f"{need_bytes} bytes free are required "
                 f"({free_bytes} available).")
    original = _sanitize_upload_filename(
        os.path.basename(file.filename or "upload"))
    raw_base = os.path.splitext(original)[0] or "upload"
    # keep the name filesystem- and header-safe (job dirs, stem files, downloads)
    base = "".join(c if (c.isalnum() or c in "-_. ") else "_" for c in raw_base).strip()[:80] or "upload"
    ext = "".join(c for c in os.path.splitext(original)[1] if c.isalnum())[:8]
    ext = ("." + ext) if ext else ""
    # Audit batch 4 round 2 (H1): a playlist/concat extension is
    # rejected outright, before the upload is probed or extracted -
    # a playlist is a list of other files/URLs, not media.
    if ext.lower() in gui.PLAYLIST_EXTENSIONS:
        raise HTTPException(
            400, "Playlist files are not accepted; upload the media "
                 "file itself.")
    job_id = uuid.uuid4().hex[:12]
    job_dir = tempfile.mkdtemp(prefix=f"{base}_", dir=OUTPUTS_ROOT)
    upload_path = os.path.join(job_dir, "upload" + ext)
    try:
        written = 0
        with open(upload_path, "wb") as f:
            while True:
                chunk = await file.read(1024 * 1024)
                if not chunk:
                    break
                written += len(chunk)
                if written > _MAX_UPLOAD_BYTES:
                    raise _UploadTooLarge()
                f.write(chunk)
    except _UploadTooLarge:
        _safe_rmtree(job_dir)
        raise HTTPException(
            413, f"Upload exceeds the {_MAX_UPLOAD_BYTES}-byte limit.")
    except Exception as e:
        _safe_rmtree(job_dir)
        # LOW (round 2, generic errors): the exception detail (which
        # can carry filesystem paths) goes to the server log only;
        # the client gets a generic message.
        print(f"[api] upload save failed: "
              f"{_sanitize_log_text(e)}", flush=True)
        raise HTTPException(400, "Could not save the upload.")
    # Feature 2: synchronous range-vs-source check so a bad range is a
    # 400 here, not a job that fails later. Only when ffprobe succeeds.
    source_dur, source_format = _probe_media_info(upload_path)
    # Audit batch 4 round 2 (H3): the 3h cap is enforced HERE, at
    # ffprobe time, before any extraction - round 1 only discovered
    # an over-long source after extracting it in _run_job (which
    # still re-checks, for uploads ffprobe cannot measure).
    if source_dur is not None and source_dur > gui.MAX_DURATION_S:
        _safe_rmtree(job_dir)
        raise HTTPException(
            400, f"Source is {source_dur / 3600:.1f}h long; this tool "
                 f"caps at 3h. Split the file and upload a part.")
    # Audit batch 4 round 2 (H1): the probed container family must be
    # on the media allowlist - a playlist probes as a playlist format
    # even when it wears a media extension.
    if source_format is not None \
            and not _format_is_allowed(source_format):
        _safe_rmtree(job_dir)
        raise HTTPException(
            400, "That file's container format is not supported.")
    if source_dur is not None:
        eff_start = start if start is not None else 0.0
        eff_dur = duration if duration is not None else source_dur - eff_start
        if eff_start >= source_dur or eff_start + eff_dur > source_dur + _RANGE_TOLERANCE_S:
            _safe_rmtree(job_dir)
            raise HTTPException(
                400, f"Audition range {eff_start}s + {eff_dur}s lies outside "
                f"the source ({source_dur:.1f}s)")
    job = {
        "created_at": time.time(),
        "filename": original,
        "model_id": model,
        "base": base,
        "job_dir": job_dir,
        "upload_path": upload_path,
        "status": "queued",
        "stage": "queued",
        "progress": 0.0,
        "message": "Queued.",
        "stems": {},
        "started_at": None,
        "completed_at": None,
        # Feature 3: the "created" line is seeded here, not logged
        # after enqueue — the worker can claim the job within ~0.25s
        # of enqueue, and a post-enqueue log call could otherwise land
        # AFTER the worker's first stage line (seen in testing).
        "log_lines": collections.deque(
            [f"{time.strftime('%H:%M:%S')} job created for {original} "
             f"with model {model}"],
            maxlen=_LOG_RING_MAX),
        # Feature 2: provisional until _run_job finalises is_audition
        # against the extracted source duration (see _job_view).
        "start_seconds": start if start is not None else 0.0,
        "duration_seconds": duration,
        "source_duration_seconds": source_dur,
        "is_audition": bool((start is not None and start > 0)
                            or duration is not None),
    }
    # Feature 3: the seeded "created" line must reach job.log BEFORE
    # the job is enqueued — the worker can claim it within ~0.25s of
    # enqueue, and any post-enqueue file write could land after the
    # worker's first stage line in the file (seen in testing). Before
    # enqueue no other thread holds this job, so this write cannot race.
    try:
        with open(os.path.join(job_dir, "job.log"), "a") as f:
            f.write(list(job["log_lines"])[0] + "\n")
    except Exception:
        pass
    queue_full = False
    with _jobs_lock:
        _jobs[job_id] = job
        while len(_jobs) > _MAX_JOBS:
            # Audit batch 4 round 2 (LOW, evict terminal only): the
            # registry bound may only evict TERMINAL jobs - popping a
            # queued/running job would orphan a live demix. Files on
            # disk are kept either way; if nothing is terminal the
            # registry simply exceeds the bound until jobs finish.
            oldest_terminal = next(
                (jid for jid, j in _jobs.items()
                 if j.get("status") in _TERMINAL_STATUSES
                 and jid != job_id), None)
            if oldest_terminal is None:
                break
            _jobs.pop(oldest_terminal)
        # Feature 3: enqueue for the single worker instead of starting
        # a thread per job. A single upload with an idle worker behaves
        # exactly as before (picked up within ~0.25s); a second upload
        # while one runs waits in this queue.
        if len(_queue) >= _MAX_QUEUE:
            # F-4: authoritative queue check (see the fail-fast check at
            # the top of this function). The job is dropped before the
            # worker ever sees it; its dir is removed below.
            _jobs.pop(job_id, None)
            _write_history_file_locked()
            queue_full = True
        else:
            _queue.append(job_id)
            position = _queue_position_locked(job_id)
            _write_history_file_locked()
    if queue_full:
        _safe_rmtree(job_dir)
        raise HTTPException(
            503, f"Job queue is full ({_MAX_QUEUE} waiting); try again later.")
    _ensure_worker()
    # queue_position/status are additions; old clients that only read
    # job_id are unaffected.
    return {"job_id": job_id, "status": "queued",
            "queue_position": position}


@api.get("/api/jobs/{job_id}")
def job_status(job_id: str):
    with _jobs_lock:
        job = _jobs.get(job_id)
        if job is None:
            raise HTTPException(404, "Unknown job id")
        return _job_view(job_id, job)


@api.post("/api/jobs/{job_id}/cancel")
def cancel_job(job_id: str):
    """Cancel a PENDING job only.

    A queued job is removed from the queue, marked cancelled, and its
    (never-demixed) job dir is removed — the same cleanup _fail does.
    A running job (extracting/trimming/demixing/writing) returns HTTP
    409: there is deliberately no fake cancel for it, and the worker
    keeps running it untouched. Cancelling an already-cancelled job is
    idempotent (returns its cancelled view); done/error jobs get 409.
    """
    with _jobs_lock:
        job = _jobs.get(job_id)
        if job is None:
            raise HTTPException(404, "Unknown job id")
        if job.get("status") == "cancelled":
            return _job_view(job_id, job)
        if job.get("status") != "queued" or job.get("_claimed"):
            raise HTTPException(
                409, f"Job is {job.get('status')} and cannot be cancelled; "
                     "only pending (queued) jobs can be cancelled.")
        job["status"] = "cancelled"
        job["stage"] = "cancelled"
        job["progress"] = 0.0
        job["message"] = "Cancelled while queued."
        job["completed_at"] = time.time()
        if job_id in _queue:
            _queue.remove(job_id)
        job_dir = job["job_dir"]
    _log(job, "[cancelled] Cancelled while queued.")
    _safe_rmtree(job_dir)
    _persist_jobs()
    with _jobs_lock:
        return _job_view(job_id, job)


@api.get("/api/jobs/{job_id}/logs")
def job_logs(job_id: str, limit: int = _LOG_ENDPOINT_DEFAULT):
    """Per-job log tail: the last `limit` lines (default 200, max 1000).

    Lines come from the in-memory ring; if the ring is empty (e.g. the
    job predates this feature) the job.log file in the job dir is read
    instead. Returns the lines in order, oldest first, plus the job's
    current status so a client can label the tail.
    """
    limit = max(1, min(int(limit), 1000))
    with _jobs_lock:
        job = _jobs.get(job_id)
        if job is None:
            raise HTTPException(404, "Unknown job id")
        status = job.get("status")
        ring = list(job.get("log_lines") or [])
        job_dir = job.get("job_dir")
    if not ring and job_dir:
        try:
            with open(os.path.join(job_dir, "job.log")) as f:
                ring = f.read().splitlines()
        except Exception:
            ring = []
    return {"job_id": job_id, "status": status,
            "lines": ring[-limit:], "count": len(ring)}


@api.get("/api/jobs/{job_id}/stems/{filename}")
def download_stem(job_id: str, filename: str):
    if not filename.endswith(".wav") or "/" in filename or "\\" in filename:
        raise HTTPException(404, "Unknown stem")
    name = filename[:-4]
    if not name or any(c not in "abcdefghijklmnopqrstuvwxyz0123456789_-" for c in name):
        raise HTTPException(404, "Unknown stem")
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
    if not _LOCAL_TOKEN and not _allow_unauthenticated():
        print("[api] UNMIXER_LOCAL_TOKEN is not set and "
              "UNMIXER_ALLOW_UNAUTHENTICATED is not enabled - "
              "refusing to start unauthenticated. Set a token (the "
              "macOS app and start-api.sh both do), or set "
              "UNMIXER_ALLOW_UNAUTHENTICATED=1 for local development.",
              flush=True)
        sys.exit(2)
    if not _LOCAL_TOKEN:
        print("[api] WARNING: UNMIXER_LOCAL_TOKEN is not set and "
              "UNMIXER_ALLOW_UNAUTHENTICATED is enabled - the API "
              "accepts unauthenticated local requests (dev mode only).",
              flush=True)
    _ensure_port_free()
    gui.get_model()  # warm-load so the first upload starts fast
    print(f"[api] serving on http://{HOST}:{PORT}", flush=True)
    uvicorn.run(api, host=HOST, port=PORT, log_level="warning")
