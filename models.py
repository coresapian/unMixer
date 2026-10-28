#!/usr/bin/env python3
"""Model registry for the unMixer backend.

Every model the app can offer is listed here with an honest stem map.
The Mixer always receives three files (dialog/music/effect) so its
timeline and export logic stay unchanged; for models that do not produce
a stem, the runner writes a silent file for it and ``stems`` records
which stems are real, derived, or silent. The UI shows that, so a
2-stem model is never presented as a true 3-stem demix.

Two dispatch types:
  * ``cdx23``     — in-process, via app.get_model(high_quality, shifts, overlap)
  * ``subprocess`` — an isolated venv runner, called as:
        <model_dir>/venv/bin/python <model_dir>/run.py
            --input <44.1kHz stereo mix WAV> --out <dir>
    The runner writes dialog.wav, music.wav, effect.wav and stems.json
    into --out. A model is ``available`` only when both the venv python
    and run.py exist; otherwise the API lists it as unavailable and
    refuses jobs for it, instead of failing mid-demix.
"""
import os

REPO_DIR = os.path.dirname(os.path.abspath(__file__))
# Model envs live next to the repo in Development/unmixer-models/ (Mac).
def _default_models_root():
    # Dev layout: REPO_DIR = .../Codebases/Production/MVSEP-CDX23, so go
    # up two levels to Codebases, then into Development/unmixer-models.
    candidates = [
        os.path.join(os.path.dirname(os.path.dirname(REPO_DIR)),
                     "Development", "unmixer-models"),
        # Bundled app layout: backend lives inside the .app, so the repo
        # relative path is meaningless; fall back to David's Codebases home.
        # SSD is canonical (2026-10-25): /Volumes/Work-Code/... first, the
        # old internal ~/coresapian_inc path second (it no longer exists).
        "/Volumes/Work-Code/coresapian_inc/Codebases/Development/unmixer-models",
        os.path.join(os.path.expanduser("~"), "coresapian_inc", "Codebases",
                     "Development", "unmixer-models"),
    ]
    for cand in candidates:
        if os.path.isdir(cand):
            return cand
    return candidates[0]


MODELS_ROOT = os.environ.get("UNMIXER_MODELS_ROOT", _default_models_root())


def _subprocess_model(model_id, name, description, real_stems, model_dir,
                      output_stems=("dialog", "music", "effect")):
    runner = os.path.join(MODELS_ROOT, model_dir, "run.py")
    python = os.path.join(MODELS_ROOT, model_dir, "venv", "bin", "python")
    return {
        "id": model_id,
        "name": name,
        "description": description,
        "stems": real_stems,
        # File stems the runner actually writes (and the Mixer shows).
        # Default is the legacy dialog/music/effect trio; htdemucs-6s
        # overrides it with its 6 separate sources, no summing.
        "output_stems": list(output_stems),
        "type": "subprocess",
        "runner": runner,
        "python": python,
        "available": os.path.isfile(runner) and os.path.isfile(python),
    }


MODELS = [
    {
        "id": "cdx23-single",
        "name": "CDX23 (single)",
        "description": "Current default: one ZFTurbo CDX23 checkpoint. Fastest, true dialog/music/effect.",
        "stems": ["dialog", "music", "effect"],
        "type": "cdx23",
        "high_quality": False, "shifts": 1, "overlap": 0.8,
        "available": True,
    },
    {
        "id": "cdx23-ensemble",
        "name": "CDX23 ensemble",
        "description": "All 3 CDX23 checkpoints averaged. Best real-movie score in the CDX23 paper; ~2x the single.",
        "stems": ["dialog", "music", "effect"],
        "type": "cdx23",
        "high_quality": True, "shifts": 1, "overlap": 0.8,
        "available": True,
    },
    {
        "id": "cdx23-ensemble-s3",
        "name": "CDX23 ensemble, shifts 3",
        "description": "3 checkpoints + shifts=3, overlap=0.9. Slowest CDX23 option (~12x the single on a 10s clip).",
        "stems": ["dialog", "music", "effect"],
        "type": "cdx23",
        "high_quality": True, "shifts": 3, "overlap": 0.9,
        "available": True,
    },
    _subprocess_model(
        "dbs-tiger", "DBS-TIGER (DnR)",
        "Cinematic dialog/music/effect, 1.0M params. Best verified DnR v2 average (10.13 dB). "
        "Warning: CPU-only on the Mac, measured 276s for a 10s clip — do not use on long films here.",
        ["dialog", "music", "effect"], "dbs-tiger"),
    _subprocess_model(
        "dbs-bsrnn", "DBS-BSRNN (DnR)",
        "Cinematic dialog/music/effect, 4.7M params. DnR v2 average 9.07 dB (music 6.48 / speech 15.01 / sfx 5.73). "
        "CPU-only on the Mac, measured 27.6s for a 10s clip — much faster than DBS-TIGER, still slow on long films.",
        ["dialog", "music", "effect"], "dbs-bsrnn"),
    _subprocess_model(
        "bandit-plus", "BandIt+ (DnR)",
        "Cinematic dialog/music/effect, 37.0M params. DnR average 11.4 dB in the paper (dialogue 15.7 / music 8.7 / effects 9.8) -- the highest DnR numbers of any model here, on DnR only, not real film audio. "
        "Checkpoint identification is inferential (Zenodo record 10160698 file dnr-3s-mus64-l1snr-plus.ckpt is never labelled BandIt+ by name) and no weights license is stated: evaluation/local use only. "
        "CPU-only on the Mac, measured 113s for a 10s clip (includes model load) -- do not use on long films here. On the dialog-free 10s test clip it put essentially everything in effects (dialog/music at 1-LSB level); do not judge the music/effect split without listening.",
        ["dialog", "music", "effect"], "bandit-plus"),
    _subprocess_model(
        "htdemucs-ft", "HTDemucs FT (vocals proxy)",
        "Music model (Demucs fine-tuned bag of 4): vocals as proxy-dialog, drums+bass+other summed as music. "
        "Effect stem is silent — Demucs cannot split music from effects, so this is NOT a true dialog/music/effect demix.",
        ["dialog", "music"], "htdemucs-ft"),
    _subprocess_model(
        "htdemucs", "HTDemucs (single)",
        "Music model (Demucs single, not the fine-tuned bag of 4): vocals as proxy-dialog, drums+bass+other summed as music. "
        "Effect stem is silent — Demucs cannot split music from effects, so this is NOT a true dialog/music/effect demix. "
        "Measured on an 8s clip on MPS: 1.9s vs 4.4s for FT, about 2.3x faster, at slightly lower quality; use it for a fast A/B against FT.",
        ["dialog", "music"], "htdemucs"),
    _subprocess_model(
        "htdemucs-6s", "HTDemucs 6s (separate stems)",
        "Music model (Demucs 6-source) with 6 SEPARATE Mixer tracks, no summing: "
        "vocals, drums, bass, guitar, piano, other. There is no effect track — "
        "effect is not a Demucs source, and Demucs cannot split music from effects. "
        "Upstream caveat: piano has bleeding/artifacts.",
        ["vocals", "drums", "bass", "guitar", "piano", "other"], "htdemucs-6s",
        output_stems=("vocals", "drums", "bass", "guitar", "piano", "other")),
    _subprocess_model(
        "bs-roformer-sw", "BS-RoFormer-SW 6-stem",
        "Music model (6 stems): vocals as proxy-dialog, drums+bass+guitar+piano+other summed as music. "
        "Effect stem is silent — it cannot split music from effects, so this is NOT a true dialog/music/effect demix. "
        "Weights license not verified — evaluation/local use only. MPS, measured 39.6s for a 10s clip.",
        ["dialog", "music"], "bs-roformer-sw"),
    _subprocess_model(
        "scnet", "SCNet (vocals proxy)",
        "Music model (SCNet, MUSDB 4-stem): vocals as proxy-dialog, drums+bass+other summed as music. "
        "Effect stem is silent — it cannot split music from effects, so this is NOT a true dialog/music/effect demix. "
        "Weights license not verified — evaluation/local use only. CPU, measured 4.5s inference for a 10s clip.",
        ["dialog", "music"], "scnet"),
    _subprocess_model(
        "roformer-viperx", "BS-RoFormer viperx ep_317",
        "Music model: vocals as proxy-dialog, instrumental as music+effect fused. Effect stem is silent.",
        ["dialog", "music"], "roformer-viperx"),
    _subprocess_model(
        "melband-kim", "Mel-Band RoFormer (Kim)",
        "Music model: vocals as proxy-dialog, instrumental as music+effect fused. Effect stem is silent.",
        ["dialog", "music"], "melband-kim"),
    _subprocess_model(
        "audiosep-speech", "AudioSep (speech query)",
        "Text-queried dialog: speech stem is real, music stem is mix-minus-dialog (rest), effect silent.",
        ["dialog"], "audiosep"),
    _subprocess_model(
        "deepfilternet", "DeepFilterNet3",
        "Dialog cleanup at up to 48 kHz, CPU real-time: dialog is enhanced speech, music is mix-minus-dialog, effect silent.",
        ["dialog"], "deepfilternet"),
]

_BY_ID = {m["id"]: m for m in MODELS}
DEFAULT_MODEL_ID = "cdx23-single"


def get_model_def(model_id):
    return _BY_ID.get(model_id)


def public_models():
    """Registry entries safe to send to the app (no local paths)."""
    return [{
        "id": m["id"], "name": m["name"], "description": m["description"],
        "stems": m["stems"], "available": m["available"],
    } for m in MODELS]
