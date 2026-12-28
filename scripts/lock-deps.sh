#!/bin/bash
# Regenerate requirements-lock.txt from requirements.txt (macOS arm64,
# the platform the backend runs on). Run on the Mac, commit the result.
# The lockfile must be generated here, not on Linux: torch and other
# packages resolve platform-specific wheels, so a Linux-resolved lock
# would pin the wrong files for the Mac backend.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -x ./venv/bin/python ]; then
  PY=./venv/bin/python
else
  PY=python3
fi
"$PY" -m pip install -q pip-tools
"$PY" -m piptools compile --no-header --generate-hashes --allow-unsafe --output-file=requirements-lock.txt requirements.txt
echo "wrote requirements-lock.txt"
