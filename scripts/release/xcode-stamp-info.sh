#!/usr/bin/env bash
# Xcode post-build phase of FondationMac (see apple/Apps/FondationMac/project.yml).
# - FondationGitCommit: commit shown in Settings > About (FONDATION_GIT_COMMIT wins over git).
# - SUPublicEDKey: Sparkle Ed25519 public key (FONDATION_UPDATE_PUBKEY wins over
#   packaging/update-public-key.txt). Without a key, the app keeps Sparkle off.
# - SUFeedURL: overridden by FONDATION_APPCAST_URL (local release rehearsals).
# - FONDATION_EMBED_DAEMON=<path>: copies that fondationd into Contents/Helpers.
set -euo pipefail

ROOT="$(cd "$SRCROOT/../../.." && pwd)"
PLIST="$TARGET_BUILD_DIR/$INFOPLIST_PATH"
PB=/usr/libexec/PlistBuddy

set_string() {
  "$PB" -c "Delete :$1" "$PLIST" >/dev/null 2>&1 || true
  "$PB" -c "Add :$1 string $2" "$PLIST"
}

COMMIT="${FONDATION_GIT_COMMIT:-$(git -C "$ROOT" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)}"
set_string FondationGitCommit "${COMMIT:0:12}"

KEY="${FONDATION_UPDATE_PUBKEY:-}"
if [ -z "$KEY" ] && [ -f "$ROOT/packaging/update-public-key.txt" ]; then
  KEY="$(grep -v '^#' "$ROOT/packaging/update-public-key.txt" | grep -m1 -v '^[[:space:]]*$' || true)"
fi
if [ -n "$KEY" ]; then
  set_string SUPublicEDKey "$KEY"
else
  "$PB" -c "Delete :SUPublicEDKey" "$PLIST" >/dev/null 2>&1 || true
  echo "note: no update public key; Sparkle stays off in this build"
fi

if [ -n "${FONDATION_APPCAST_URL:-}" ]; then
  set_string SUFeedURL "$FONDATION_APPCAST_URL"
fi

if [ -n "${FONDATION_EMBED_DAEMON:-}" ]; then
  HELPERS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
  mkdir -p "$HELPERS"
  cp -f "$FONDATION_EMBED_DAEMON" "$HELPERS/fondationd"
  chmod 755 "$HELPERS/fondationd"
  echo "embedded $FONDATION_EMBED_DAEMON"
fi
