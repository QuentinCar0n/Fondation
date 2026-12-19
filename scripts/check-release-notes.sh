#!/usr/bin/env bash
# Warns when VERSION moved past the newest "What's New" edition.
#
# The release notes the apps show live in
# apple/Packages/FondationKit/Sources/FondationKit/WhatsNew/release-notes.json, one edition per
# marketing version, written from the user-facing parts of CHANGELOG.md. When a release bumps
# VERSION to a new minor or major version without a matching edition, users see the previous notes
# again (or none). Patch releases reuse the edition of their feature release, so they only warn
# with --strict.
#
# Usage: scripts/check-release-notes.sh [--strict]
# Exit 0 with a warning by default (pre-commit, bump-version.sh); exit 1 with --strict, or when the
# JSON does not parse or contains an em dash.
set -euo pipefail
cd "$(dirname "$0")/.."
NOTES=apple/Packages/FondationKit/Sources/FondationKit/WhatsNew/release-notes.json
STRICT=${1:-}

python3 - "$NOTES" "$(tr -d '[:space:]' < VERSION)" "$STRICT" <<'EOF'
import json, sys

path, version, strict = sys.argv[1], sys.argv[2], sys.argv[3] == "--strict"
try:
    raw = open(path, encoding="utf-8").read()
    notes = json.loads(raw)
except Exception as e:
    print(f"error: {path} does not parse: {e}")
    sys.exit(1)
if "—" in raw:
    print(f"error: {path} contains an em dash; rephrase")
    sys.exit(1)

def parts(v):
    core = v.split("-")[0].split("+")[0]
    return tuple(int(x) if x.isdigit() else 0 for x in (core.split(".") + ["0", "0", "0"])[:3])

editions = notes.get("editions", [])
for e in editions:
    for key in ("version", "id", "items"):
        if key not in e:
            print(f"error: an edition lacks '{key}'")
            sys.exit(1)
    for i in e["items"]:
        if i.get("kind") not in ("new", "improved", "fixed"):
            print(f"error: item '{i.get('title')}' has kind '{i.get('kind')}' (new, improved or fixed)")
            sys.exit(1)

ids = [e["id"] for e in editions]
if len(ids) != len(set(ids)):
    print("error: two editions share an id")
    sys.exit(1)

if not editions:
    print(f"warning: {path} has no edition; the What's New sheet never shows")
    sys.exit(1 if strict else 0)

newest = max(editions, key=lambda e: parts(e["version"]))
v, n = parts(version), parts(newest["version"])
if n > v:
    print(f"warning: newest notes edition {newest['version']} is ahead of VERSION {version}; it ships only once VERSION reaches it")
    sys.exit(0)
if n == v:
    sys.exit(0)
feature = v[:2] != n[:2]
msg = (f"warning: VERSION is {version} but the newest What's New edition is {newest['version']}. "
       f"Add an edition for {version} to {path} (new id, items in plain user language from CHANGELOG.md).")
if feature:
    print(msg)
    sys.exit(1 if strict else 0)
if strict:
    print(msg + " (patch release: the previous edition is reused)")
    sys.exit(1)
EOF
