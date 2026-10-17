#!/bin/bash
# Launch the MVSEP-CDX23 local web GUI (localhost only).
cd "$(dirname "$0")"
exec ./venv/bin/python app.py
