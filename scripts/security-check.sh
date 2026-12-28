#!/bin/bash
# Local security checks for unMixer. There is no CI in this repo
# (David's standing rule) — run this locally before merging.
# Checks: dependency audit, lockfile sync, secret-pattern grep.
set -euo pipefail
cd "$(dirname "$0")/.."
# Audit batch 4 round 2 (MEDIUM, lockfile): the hashed lockfile is
# REQUIRED - a missing lockfile fails the check, it is not skipped.
if [ ! -f requirements-lock.txt ]; then
  echo "error: requirements-lock.txt is missing; regenerate it with scripts/lock-deps.sh and commit it" >&2
  exit 1
fi

# Audit batch 4 round 2 (MEDIUM, tool venv): the check tools run
# from their own PINNED venv, never installed into the backend venv
# (the old script pip-installed unpinned tools into ./venv per run).
TOOLS_VENV=".venv-tools"
TOOLS_PY="$TOOLS_VENV/bin/python"
if [ ! -x "$TOOLS_PY" ]; then
  # Build the tools venv from the backend venv's interpreter so its
  # Python version matches the platform the lockfile targets (a
  # stray newer python3 cannot resolve the pinned wheels).
  if [ -x ./venv/bin/python ]; then
    BASE_PY=./venv/bin/python
  else
    BASE_PY=python3
  fi
  "$BASE_PY" -m venv "$TOOLS_VENV"
  "$TOOLS_PY" -m pip install -q "pip-audit==2.7.3" "pip-tools==7.4.1"
fi

echo "== pip-audit (direct deps) =="
"$TOOLS_PY" -m pip_audit -r requirements.txt

echo "== lockfile sync =="
"$TOOLS_PY" -m piptools compile --no-header --check --output-file=requirements-lock.txt requirements.txt

echo "== secret-pattern grep (tracked files) =="
# Patterns for the kinds of secrets this repo must never contain.
# (The Google OAuth client ID in AuthManager.swift is a public
# identifier, not a secret, and does not match these patterns.)
if git grep -nE '(AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]+|sk-[A-Za-z0-9]{20,})' -- . ':!scripts/security-check.sh'; then
  echo "possible secret found above" >&2
  exit 1
fi

echo "security-check: OK"
