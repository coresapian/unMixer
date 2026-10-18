#!/bin/bash
# Launch the MVSEP-CDX23 REST API backend (localhost only).
cd "$(dirname "$0")"
exec ./venv/bin/python api.py
