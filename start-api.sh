#!/bin/bash
# Launch the MVSEP-CDX23 REST API backend (localhost only).
cd "$(dirname "$0")"
[ -x ./venv/bin/python ] || { echo "venv not found at ./venv - set up the Python env first (see SETUP.md)."; exit 1; }
if curl -s -m 2 http://127.0.0.1:7861/api/health | grep -q '"ok":true'; then
  echo "API already running at http://127.0.0.1:7861 - not starting another."
  exit 0
fi
exec ./venv/bin/python api.py
