#!/bin/bash
# Launch the unMixer REST API backend (localhost only).
cd "$(dirname "$0")"
[ -x ./venv/bin/python ] || { echo "venv not found at ./venv - set up the Python env first (see SETUP.md)."; exit 1; }
# Per-launch token (F-3/F-8): the API requires it when set. Reuse one
# from the environment, or generate an ephemeral one so a hand-started
# backend is protected too.
export UNMIXER_LOCAL_TOKEN="${UNMIXER_LOCAL_TOKEN:-$(python3 -c 'import secrets; print(secrets.token_hex(32))')}"
if curl -s -m 2 -H "Authorization: Bearer $UNMIXER_LOCAL_TOKEN" http://127.0.0.1:7861/api/health | grep -q '"ok":true'; then
  echo "API already running at http://127.0.0.1:7861 - not starting another."
  exit 0
fi
exec ./venv/bin/python api.py
