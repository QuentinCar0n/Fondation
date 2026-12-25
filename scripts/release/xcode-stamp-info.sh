#!/usr/bin/env bash
# Xcode post-build phase of FondationMac (see apple/Apps/FondationMac/project.yml).
# - FondationGitCommit: commit shown in Settings > About (FONDATION_GIT_COMMIT wins over git).
# - SUPublicEDKey: Sparkle Ed25519 public key (FONDATION_UPDATE_PUBKEY wins over
#   packaging/update-public-key.txt). Without a key, the app keeps Sparkle off.
# - SUFeedURL: overridden by FONDATION_APPCAST_URL (local release rehearsals).
# - FONDATION_EMBED_DAEMON=<path>: copies that fondationd into Contents/Helpers.
# - FONDATION_EMBED_COMPUTER_HELPER=<path>: copies FondationComputerHelper.app into Contents/Helpers.
# - FONDATION_EMBED_VITALS_HELPER=<path>: copies fondation-vitals into Contents/Helpers.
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
  # New file, never an in-place overwrite: copying over a binary that already ran keeps its inode,
  # and the kernel then kills the next launch with "Code Signature Invalid".
  rm -f "$HELPERS/fondationd"
  cp "$FONDATION_EMBED_DAEMON" "$HELPERS/fondationd"
  chmod 755 "$HELPERS/fondationd"
  echo "embedded $FONDATION_EMBED_DAEMON"
fi

# FONDATION_EMBED_SPEECH=<dir>: the release build dir of apple/Tools/FondationSpeechHelper
# (scripts/release/build-speech-helper.sh). Copies fondation-speech into Contents/Helpers and
# whisper.framework into Contents/Frameworks (dictation: Whisper and Apple speech for fondationd).
if [ -n "${FONDATION_EMBED_SPEECH:-}" ]; then
  HELPERS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
  FRAMEWORKS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Frameworks"
  mkdir -p "$HELPERS" "$FRAMEWORKS"
  rm -f "$HELPERS/fondation-speech" # new inode, see fondationd above
  cp "$FONDATION_EMBED_SPEECH/fondation-speech" "$HELPERS/fondation-speech"
  chmod 755 "$HELPERS/fondation-speech"
  rm -rf "$FRAMEWORKS/whisper.framework"
  cp -R "$FONDATION_EMBED_SPEECH/whisper.framework" "$FRAMEWORKS/whisper.framework"
  echo "embedded speech helper from $FONDATION_EMBED_SPEECH"
fi

# FONDATION_EMBED_COMPUTER_HELPER=<path to FondationComputerHelper.app>
# (scripts/release/build-computer-helper.sh): copied into Contents/Helpers, where fondationd looks
# for it to relaunch it (helper_launcher.rs). sign-mac-app.sh signs it before the app.
if [ -n "${FONDATION_EMBED_COMPUTER_HELPER:-}" ]; then
  HELPERS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
  mkdir -p "$HELPERS"
  # New files, never an in-place overwrite: a copy over a bundle that already ran keeps its
  # inodes, and the kernel then refuses the next launch ("Code Signature Invalid").
  rm -rf "$HELPERS/FondationComputerHelper.app"
  ditto "$FONDATION_EMBED_COMPUTER_HELPER" "$HELPERS/FondationComputerHelper.app"
  echo "embedded $FONDATION_EMBED_COMPUTER_HELPER"
else
  # Not asked for: drop a copy an earlier build left in the same DerivedData, so a stale helper
  # never ships.
  rm -rf "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/FondationComputerHelper.app"
fi

# FONDATION_EMBED_VITALS_HELPER=<path to fondation-vitals> (scripts/release/build-vitals-helper.sh):
# copied next to fondationd, which lists the Vitals extension only when it is there. Removed first
# in every case: a new inode (see fondationd above), and no stale copy of an earlier build.
rm -f "$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers/fondation-vitals"
if [ -n "${FONDATION_EMBED_VITALS_HELPER:-}" ]; then
  HELPERS="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
  mkdir -p "$HELPERS"
  cp "$FONDATION_EMBED_VITALS_HELPER" "$HELPERS/fondation-vitals"
  chmod 755 "$HELPERS/fondation-vitals"
  echo "embedded $FONDATION_EMBED_VITALS_HELPER"
fi
