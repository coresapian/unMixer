#!/bin/bash
# Local security checks for unMixer. There is no CI in this repo
# (David's standing rule) — run this locally before merging.
# Checks: dependency audit, lockfile sync, secret-pattern grep.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -x ./venv/bin/python ]; then
  PY=./venv/bin/python
else
  PY=python3
fi

echo "== pip-audit (direct deps) =="
"$PY" -m pip install -q pip-audit
"$PY" -m pip_audit -r requirements.txt

if [ -f requirements-lock.txt ]; then
  echo "== lockfile sync =="
  "$PY" -m pip install -q pip-tools
  "$PY" -m piptools compile --no-header --check --output-file=requirements-lock.txt requirements.txt
fi

echo "== secret-pattern grep (tracked files) =="
# Patterns for the kinds of secrets this repo must never contain.
# (The Google OAuth client ID in AuthManager.swift is a public
# identifier, not a secret, and does not match these patterns.)
if git grep -nE '(AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]+|sk-[A-Za-z0-9]{20,})' -- . ':!scripts/security-check.sh'; then
  echo "possible secret found above" >&2
  exit 1
fi

echo "security-check: OK"
