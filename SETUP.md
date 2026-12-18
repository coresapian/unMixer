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

## REST API backend (2026-10-17)

`api.py` serves the same pipeline over HTTP (localhost only) for the native app.

```bash
./start-api.sh   # serves http://127.0.0.1:7861
```

- `GET /api/health` → `{"ok": true}`
- The API requires a per-launch bearer token when `UNMIXER_LOCAL_TOKEN`
  is set (the macOS app generates one per launch; `start-api.sh`
  generates one for hand-started backends): send
  `Authorization: Bearer <token>` on every request. Without the token
  the API answers 401; cross-origin browser requests are rejected 403.
- `POST /api/jobs` (multipart field `file`) → `{"job_id": ...}`
- `GET /api/jobs/{id}` → status / progress / stem URLs
- `GET /api/jobs/{id}/stems/{dialog|music|effect}.wav` → wav download
- Jobs run in background threads; failures report `status: error` and clean up.

## Native macOS app (2026-10-17)

`macos/unMixer/` — hand-written Xcode project (macOS 14+, SwiftUI,
`com.coresapian.unMixer`, no third-party deps). The app spawns `./start-api.sh`s
## REST API backend (2026-10-17)

api.py serves the same pipeline over HTTP (localhost only) for the native app.

    ./start-api.sh   # serves http://127.0.0.1:7861

- GET /api/health -> {"ok": true}
- POST /api/jobs (multipart field "file") -> {"job_id": ...}
- GET /api/jobs/{id} -> status / progress / stem URLs
- GET /api/jobs/{id}/stems/{dialog|music|effect}.wav -> wav download
- Jobs run in background threads; failures report status "error" and clean up.

## Native macOS app (2026-10-17, uncommitted)

macos/unMixer/ — hand-written Xcode project (macOS 14+, SwiftUI,
com.coresapian.unMixer, no third-party deps). The app spawns the api.py
backend as a child process on launch, polls /api/health until ready, and kills
the child on quit. UI: drag-and-drop or Choose File, per-job progress, per-stem
Save dialog + Reveal in Finder.

Built app (unsigned Debug): macos/build/unMixer.app — double-click to run.
Installed copy: /Applications/unMixer.app.
Rebuild: open macos/unMixer/unMixer.xcodeproj in Xcode, or run:
xcodebuild -project unMixer.xcodeproj -scheme unMixer CODE_SIGNING_ALLOWED=NO

The default video /Users/core/Pictures/Breckenridge Lamppost/MVI_8837.MP4
is preloaded: it auto-demixes on launch when the file exists.

## Housekeeping

- Every upload leaves a job dir under `./outputs/` (upload + mixture.wav +
  3 stems). They accumulate forever — clean up with e.g.:
  `find ./outputs -maxdepth 1 -mtime +30 -exec rm -rf {} +`
- The API keeps the last 200 jobs in memory; older job dirs stay on disk.
- Only one demix runs at a time (per machine) to avoid MPS memory spikes.

### Mixer

Completed jobs have a **Mix** button (own window): video playback of the
original upload, three channel strips (dialog / music / effect — volume +
mute via AVAudioEngine), transport with scrubber (seek re-syncs the stems),
and **Export…** which bakes the chosen levels into a new video with ffmpeg
(amix, -c:v copy, -c:a aac).

## App Store distribution (2026-10-17)

The app is structured for the Mac App Store: Core Data + CloudKit persistence
(DemixRecord library, audio stays local), client-side Sign in with Apple /
Google (PKCE, no server), first-launch sign-in gate with skip, sandbox +
iCloud + Apple-sign-in entitlements (`macos/unMixer/unMixer/unMixer.entitlements`,
wired into Debug AND Release), Google OAuth callback scheme
(`com.coresapian.unMixer`, via INFOPLIST_KEY_CFBundleURLTypes).

### 's manual steps (can't be done over SSH)

1. **CloudKit container**: developer portal → Certificates, Identifiers &
   Profiles → Identifiers → iCloud Containers → create
   `iCloud.com.coresapian.mvdemixer`; on the App ID
   (`com.coresapian.unMixer`) enable the iCloud capability with CloudKit
   checked. (The container id lives in ONE constant,
   `kCloudKitContainerID` in Persistence.swift.)
2. **Google OAuth client**: Google Cloud Console → APIs & Services →
   Credentials → Create Credentials → OAuth client ID → application type
   "iOS" (Google's type for Apple platforms). Add
   `com.coresapian.unMixer:/oauth2redirect` as an authorized redirect URI,
   then paste the client ID into `GOOGLE_CLIENT_ID` in AuthManager.swift.
   (Until then, Google sign-in shows a "not configured" message; Apple
   sign-in works as soon as the app is signed with the capability.)
3. **Archive + submit**: open `macos/unMixer/unMixer.xcodeproj` in Xcode
   on the Mac, pick the unMixer scheme → Product → Archive → Distribute
   App → Mac App Store. Must run in his local Terminal/Xcode — SSH can't
   reach the login keychain.

### Known packaging work before submission

- The app currently spawns the repo's `venv/bin/python` for the backend.
  Under the App Store sandbox that path is unreachable — the Python
  runtime + torch + model must be BUNDLED inside the .app (e.g. under
  `Contents/Resources`) and BackendManager's `repoDir` repointed at the
  bundle. Local unsigned builds are unaffected (entitlements inert with
  CODE_SIGNING_ALLOWED=NO).
- CloudKit sync of records activates only in the signed build with the
  container from step 1. The app detects the missing entitlement at
  runtime and uses a plain local SQLite store instead (verified: no crash).
- v1 syncs RECORDS only; audio files stay on the Mac that made them. A
  record synced to a second Mac appears in its Library with "Files not on
  this Mac" until file sync is added.
