# MVSEP-CDX23 — local setup (MacBook)

Cinematic sound demixing (dialog / music / effect stems) with a local web GUI.
Set up 2026-10-17. Pushed 2026-10-17 to private GitHub repo
Data-based-eng/MVSEP-CDX23 (tag v1).

## What it is

- Repo: ZFTurbo/MVSEP-CDX23-Cinematic-Sound-Demixing (Demucs4-HT based, trained on DnR)
- Location: `/Users/core/coresapian_inc/Codebases/Experiments/MVSEP-CDX23`
- Weights: `models/97d170e1-dbb4db15.th` (51 MB, from the repo's v1.0.0 GitHub release)
- Python: dedicated venv at `./venv` (Python 3.12, Homebrew)
- Key deps: torch 2.14.1 (Apple Silicon build, **MPS enabled**), demucs 4.1.0,
  gradio 6.30.0, librosa 1.0.0, soundfile, ffmpeg 9.0.2 (Homebrew, already present)
- `demucs4/` and `inference.py` are pristine upstream (verified byte-identical
  to ZFTurbo main 2026-10-17). Project-owned files: `app.py`, `start.sh`,
  `requirements.txt`, this file.

## Launch the GUI

```bash
cd /Users/core/coresapian_inc/Codebases/Experiments/MVSEP-CDX23
./start.sh
```

Then open **http://127.0.0.1:7860** in a browser (if 7860 is busy the app
picks the next free port up to 7870 and prints it). Bound to 127.0.0.1 only —
localhost, nothing public.

Workflow: drag & drop an mp4/mov (audio files also accepted) → server extracts
the audio with ffmpeg → runs the CDX23 demixer → returns downloadable
`<name>_dialog.wav`, `<name>_music.wav`, `<name>_effect.wav`.
Per-upload results are also saved under `./outputs/<videoname>_<timestamp>_<id>/`.

## Verified working (2026-10-17)

- `inference.py` on the 8 s test mix: 5 stems written in 9 s on CPU.
- MPS path: 8 s of audio demixed in 4.2 s; 10 s video → 3 stems in ~2 s end-to-end.
- Gradio server served HTTP 200 on 127.0.0.1:7860 (smoke-tested, then stopped).
- Code-review pass 2026-10-17: `app.py` hardened (see Notes).

## Notes / open items

- Default (single checkpoint) is fast on MPS. `--high_quality` (3 checkpoints)
  exists in `inference.py` but is ~3x slower; the GUI uses the single model.
- Long videos (30+ min) will take a few minutes and need RAM for the full
  waveform — the model processes the whole file at once. Inputs over 3h are
  refused with an ffmpeg split command.
- Failure handling: corrupt files / missing audio streams / missing ffmpeg
  produce a readable error in the UI (not a traceback), and the failed upload's
  output dir is deleted.
- Test artifacts left in the repo: `test_mix.wav`, `test_video.mp4`, `results/`,
  `outputs/` — delete if you want a clean tree.
