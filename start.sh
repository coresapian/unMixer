#!/bin/bash
# Launch the MVSEP-CDX23 local web GUI (localhost only).
cd "$(dirname "$0")"
[ -x ./venv/bin/python ] || { echo "venv not found at ./venv - set up the Python env first (see SETUP.md)."; exit 1; }
exec ./venv/bin/python app.py
