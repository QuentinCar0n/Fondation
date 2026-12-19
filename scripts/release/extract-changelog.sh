#!/usr/bin/env bash
# Prints the CHANGELOG.md section of a version (release notes).
#   scripts/release/extract-changelog.sh 0.2.0
set -euo pipefail
V="${1#v}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
awk -v v="$V" '
  $0 ~ "^## \\[" v "\\]" {on=1; next}
  on && /^## \[/ {exit}
  on && /^\[[^]]+\]: / {exit}
  on {print}' "$ROOT/CHANGELOG.md" | sed -e '/./,$!d'
