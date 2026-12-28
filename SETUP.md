# Setup

unMixer separates cinematic audio into dialog, music, and effect stems with the CDX23 demixing model. The repository provides a local web interface, a FastAPI service, and a native macOS application. For the documentation index, see [the repository readme](./README.md).

## Components

- Model: CDX23, based on Demucs4-HT and trained on the DnR dataset. The checkpoint is stored at `models/97d170e1-dbb4db15.th`.
- Web interface: `app.py`, served on localhost.
- API service: `api.py`, served on localhost for the native application.
- Command-line entry point: `inference.py`.
- Model registry: `models.py` lists the additional demixing models available to the backend.
- Native application: `macos/unMixer/`, a SwiftUI Xcode project with bundle identifier `com.coresapian.unMixer` and no third-party Swift dependencies recorded in the project.

## Prerequisites

- Python 3.12, with a virtual environment at `./venv`.
- Python dependencies pinned in `requirements.txt`, including `torch` 2.14.1, `demucs` 4.1.0, `gradio` 6.30.0, `librosa` 1.0.0, `soundfile` 0.14.0, `fastapi` 0.143.3, and `uvicorn` 0.54.0.
- `ffmpeg`, used to extract audio from uploaded video files.

## Installation

```bash
python3 -m venv venv
./venv/bin/pip install -r requirements.txt
```

## Web interface

```bash
./start.sh
```

The web interface is available at `http://127.0.0.1:7860`. When port 7860 is busy, the application selects the next free port up to 7870 and prints the selected port. The service binds to localhost only and requires sign-in: the user name is `unmixer` and the password is the `UNMIXER_GUI_TOKEN` value when that variable is set, otherwise an ephemeral password generated per launch and printed to the launching terminal. Its request queue is capped (8 waiting, 1 at a time).

Workflow: an operator supplies an MP4, MOV, or audio file. The server extracts the audio with `ffmpeg`, runs the demixer, and returns downloadable `<name>_dialog.wav`, `<name>_music.wav`, and `<name>_effect.wav` files. Per-upload results are also saved under `./outputs/<videoname>_<timestamp>_<id>/`.

The default single-checkpoint configuration runs on Metal Performance Shaders when available. The `--high_quality` parameter of `inference.py` uses three checkpoints and is approximately three times slower. Inputs longer than three hours are refused with an `ffmpeg` split command. Corrupt files, missing audio streams, and missing `ffmpeg` produce a readable error in the interface, and the failed upload output directory is deleted.

## API service

```bash
./start-api.sh
```

The API service is available at `http://127.0.0.1:7861` and binds to localhost only. A per-launch bearer token is required: the macOS application and `start-api.sh` each generate one and pass it to the backend, and the backend refuses to start without one. For local development only, setting `UNMIXER_ALLOW_UNAUTHENTICATED=1` explicitly opts into unauthenticated mode (a loud warning is printed at startup); there is no other unauthenticated mode. The Host header must name a loopback host whether or not a token is set, and there is no supported non-loopback bind. The interactive API documentation endpoints are disabled. An unauthenticated `GET /api/identity` returns only the service identity so a client can verify the listener before sending the token.

- `GET /api/health` returns `{"ok": true}`.
- `POST /api/jobs` accepts a multipart field named `file` and returns a job identifier.
- `GET /api/jobs/{id}` returns job status, progress, and stem URLs.
- `GET /api/jobs/{id}/stems/{dialog|music|effect}.wav` returns a stem download.

Jobs run in background threads. Failures report an error status and clean up. The API keeps the last 200 jobs in memory; older job directories remain on disk. One demix runs at a time to limit memory use. Every upload leaves a job directory under `./outputs/`; old job directories require manual removal, for example:

```bash
find ./outputs -maxdepth 1 -mtime +30 -exec rm -rf {} +
```

## Native macOS application

The macOS application spawns the `api.py` backend as a child process on launch, polls `/api/health` until the backend is ready, and terminates the child process on quit. The interface supports drag-and-drop and file selection, per-job progress, and per-stem save dialogs.

Build the application without code signing:

```bash
xcodebuild -project macos/unMixer/unMixer.xcodeproj -scheme unMixer CODE_SIGNING_ALLOWED=NO
```

Completed jobs provide a Mix window with video playback of the original upload, three channel strips (dialog, music, and effect, with volume and mute controls), transport with scrubber, and an export function that bakes the selected levels into a new video with `ffmpeg`.

## App Store distribution

The application uses Core Data with CloudKit persistence for the library; audio files remain local. Sign-in supports Apple and Google providers on the client side. Entitlements for the sandbox, iCloud, and Apple sign-in are defined in `macos/unMixer/unMixer/unMixer.entitlements`.

Distribution configuration requires the following external setup:

1. CloudKit container: create the container `iCloud.com.coresapian.mvdemixer` in the developer portal and enable the iCloud capability with CloudKit for the application identifier `com.coresapian.unMixer`. The container identifier is defined by the `kCloudKitContainerID` constant in `Persistence.swift`.
2. Google OAuth client: create an OAuth client in Google Cloud Console with application type iOS, register `com.coresapian.unMixer:/oauth2redirect` as an authorized redirect URI, and record the client identifier in the `GOOGLE_CLIENT_ID` constant in `AuthManager.swift`. Until a client identifier is configured, Google sign-in reports a not-configured message; Apple sign-in operates in signed builds with the capability enabled.
3. Archive and submission: open `macos/unMixer/unMixer.xcodeproj` in Xcode, select the unMixer scheme, and use Product, Archive, then Distribute App, Mac App Store.

Known limitations for signed distribution:

- CloudKit record sync activates only in a signed build with the container configured. Without the entitlement, the application uses a local SQLite store.
- Library records sync between machines; audio files remain on the machine that created them. A synced record on another machine reports that its files are not present on that machine.
