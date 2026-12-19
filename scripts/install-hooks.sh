#!/usr/bin/env bash
# Turns on the repository's git hooks for this clone (scripts/githooks/pre-commit: rustfmt,
# cargo check, swift build of FondationKit and the file size check on what a commit stages).
# Run once per clone:
#   scripts/install-hooks.sh
# Undo with: git config --unset core.hooksPath
set -euo pipefail
cd "$(dirname "$0")/.."

current="$(git config --get core.hooksPath || true)"
if [ "$current" = "scripts/githooks" ]; then
  echo "install-hooks: already on (core.hooksPath = scripts/githooks)"
  exit 0
fi
if [ -n "$current" ]; then
  echo "install-hooks: replacing core.hooksPath = $current"
fi
chmod +x scripts/githooks/*
git config core.hooksPath scripts/githooks
echo "install-hooks: on (core.hooksPath = scripts/githooks)"
