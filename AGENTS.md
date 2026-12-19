# Agents

## Project overview for agents

unMixer is a cinematic sound demixing application. A Python backend separates audio into dialog, music, and effect stems with the CDX23 model and additional models registered in `models.py`. The backend provides a Gradio web interface in `app.py`, a FastAPI service in `api.py`, and a command-line entry point in `inference.py`. A native macOS application under `macos/unMixer/` consumes the FastAPI service. The static site files at the repository root (`index.html`, `privacy.html`, `terms.html`, `support.html`, `404.html`, `style.css`) present the product and legal pages.

- Runtime: Python 3.12 with a virtual environment at `./venv`, as recorded in `requirements.txt`.
- Dependencies: pinned in `requirements.txt`, including `torch`, `demucs`, `gradio`, `librosa`, `soundfile`, `numpy`, `scipy`, `fastapi`, `uvicorn`, and `python-multipart`.
- Model checkpoint: `models/97d170e1-dbb4db15.th`, tracked with Git LFS according to `.gitattributes`.
- macOS application: Swift and SwiftUI, bundle identifier `com.coresapian.unMixer`, Xcode project at `macos/unMixer/unMixer.xcodeproj`.

## Build, test, and verification commands

Install dependencies into the virtual environment:

```bash
python3 -m venv venv
./venv/bin/pip install -r requirements.txt
```

Run the web interface (localhost, port 7860 by default):

```bash
./start.sh
```

Run the API service (localhost, port 7861 by default):

```bash
./start-api.sh
```

Run the Python characterization tests:

```bash
./venv/bin/python -m pytest tests/ -q
```

Build the macOS application without code signing:

```bash
xcodebuild -project macos/unMixer/unMixer.xcodeproj -scheme unMixer CODE_SIGNING_ALLOWED=NO
```

No linter is configured. No formatter is configured. No typechecker is configured.

## Repository structure

- `app.py`: Gradio web interface and shared demixing logic.
- `api.py`: FastAPI service used by the macOS application.
- `inference.py`: Command-line demixing entry point based on `demucs4/`.
- `models.py`: Registry of demixing models available to the backend.
- `ab_run.py`: A/B comparison runner for registered models.
- `demucs4/`: Demucs4 model implementation used by `inference.py`.
- `tests/`: Python characterization tests.
- `macos/unMixer/`: Xcode project, Swift sources, and XCTest target.
- `macos/package/`: Backend bundling scripts for the macOS application.
- `docs/`: Documentation and documentation assets.
- `SETUP.md`: Setup and operation guide.
- `DEPLOY.md`: Static site deployment notes.
- `requirements.txt`: Pinned Python dependencies.
- `start.sh`, `start-api.sh`: Local launch scripts for the web interface and the API service.
- `testflight-mac.sh`: TestFlight archive and upload script for the macOS application.

## Code style and conventions

- Python scripts use the `#!/usr/bin/env python3` shebang where they serve as entry points.
- Shell launch scripts use `bash` and resolve paths relative to the script location.
- Configuration is read from environment variables, including `UNMIXER_OUTPUTS`, `UNMIXER_PORT`, `UNMIXER_MODELS_ROOT`, `UNMIXER_HIGH_QUALITY`, `UNMIXER_SHIFTS`, and `UNMIXER_OVERLAP`.
- The API service binds to localhost only.

## Boundaries and prohibitions

- Agents MUST comply with [the documentation rules](./docs/DOCUMENTATION_RULES.md).
- Agents MUST NOT commit secrets, credentials, or populated environment files.
- Agents MUST NOT edit the model checkpoint binary under `models/` as a text file; the checkpoint is tracked with Git LFS.
- Agents MUST NOT disable tests or bypass verification steps to complete a change.
- Generated run outputs under `outputs/` and `results/` are excluded through `.gitignore` and MUST NOT be committed.

## Authoritative documentation references

- [Documentation rules](./docs/DOCUMENTATION_RULES.md)
- [Repository readme](./README.md)
- [Repository changelog](./CHANGELOG.md)
- [Setup guide](./SETUP.md)
- [Deployment notes](./DEPLOY.md)
