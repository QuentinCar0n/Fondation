#!/usr/bin/env bash
# Submits a .zip, .dmg or .pkg to Apple notarization, waits, then staples.
#   scripts/release/notarize.sh FILE [STAPLE_TARGET]
# Credentials, either:
#   APPLE_API_KEY_PATH (.p8 file), APPLE_API_KEY_ID, APPLE_API_ISSUER_ID   (App Store Connect API key)
#   APPLE_ID, APPLE_APP_PASSWORD (app-specific password), APPLE_TEAM_ID
# STAPLE_TARGET defaults to FILE (a .zip cannot be stapled: pass the .app instead).
set -euo pipefail
FILE="${1:?file to notarize}"
TARGET="${2:-$FILE}"
if [ -n "${APPLE_API_KEY_PATH:-}" ]; then
  AUTH=(--key "$APPLE_API_KEY_PATH" --key-id "${APPLE_API_KEY_ID:?}" --issuer "${APPLE_API_ISSUER_ID:?}")
elif [ -n "${APPLE_ID:-}" ]; then
  AUTH=(--apple-id "$APPLE_ID" --password "${APPLE_APP_PASSWORD:?}" --team-id "${APPLE_TEAM_ID:?}")
else
  echo "no notarization credentials" >&2
  exit 3
fi
OUT="$(mktemp)"
xcrun notarytool submit "$FILE" "${AUTH[@]}" --wait --timeout 45m --output-format json | tee "$OUT"
STATUS="$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "$OUT")"
ID="$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("id",""))' "$OUT")"
if [ "$STATUS" != "Accepted" ]; then
  echo "notarization $STATUS; log:" >&2
  if [ -n "$ID" ]; then xcrun notarytool log "$ID" "${AUTH[@]}" >&2 || true; fi
  exit 1
fi
xcrun stapler staple "$TARGET"
xcrun stapler validate "$TARGET"
