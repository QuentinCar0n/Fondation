#!/usr/bin/env bash
# Copies the pure decision rules of Jumpspace (crates/jumpspace-policy/src) into
# vendor/jumpspace-policy/src, unchanged. Jumpspace is the canonical source: never edit the
# copy by hand, change Jumpspace, then run this script and record the commit in
# vendor/jumpspace-policy/JUMPSPACE_SYNC.md.
#
#   scripts/sync-jumpspace-policy.sh [path/to/jumpspace]   (default: ~/Desktop/jumpspace)
#
# It only reads the Jumpspace repository.
set -euo pipefail
src="${1:-$HOME/Desktop/jumpspace}/crates/jumpspace-policy/src"
dst="$(cd "$(dirname "$0")/.." && pwd)/vendor/jumpspace-policy/src"
[ -d "$src" ] || { echo "no Jumpspace policy sources at $src" >&2; exit 1; }
rm -rf "$dst"
mkdir -p "$dst"
cp -R "$src"/. "$dst"/
commit="$(git -C "$src" rev-parse --short HEAD 2>/dev/null || echo unknown)"
dirty="$(git -C "$src" status --porcelain -- . 2>/dev/null | head -1)"
echo "Copied jumpspace-policy from $commit${dirty:+ (with uncommitted changes)}."
echo "Update the commit in vendor/jumpspace-policy/JUMPSPACE_SYNC.md."
