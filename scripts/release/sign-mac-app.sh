#!/usr/bin/env bash
# Signs Fondation.app inside out with the hardened runtime.
#   MAC_SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" scripts/release/sign-mac-app.sh APP
# Without MAC_SIGN_IDENTITY the app is signed ad hoc ("-"): it runs on this Mac but is not
# notarizable, and Gatekeeper blocks it on other Macs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
APP="${1:?path to Fondation.app}"
ID="${MAC_SIGN_IDENTITY:--}"
ENT="$ROOT/apple/Apps/FondationMac/Fondation.entitlements"
FLAGS=(--force --options runtime --sign "$ID")
[ "$ID" != "-" ] && FLAGS+=(--timestamp)
[ -n "${MAC_SIGN_KEYCHAIN:-}" ] && FLAGS+=(--keychain "$MAC_SIGN_KEYCHAIN")

sign() { codesign "${FLAGS[@]}" "$@"; }

SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
if [ -d "$SPARKLE" ]; then
  B="$SPARKLE/Versions/B"
  # Order from the Sparkle documentation (sandboxing and code signing).
  [ -d "$B/XPCServices/Installer.xpc" ] && sign "$B/XPCServices/Installer.xpc"
  [ -d "$B/XPCServices/Downloader.xpc" ] && sign --preserve-metadata=entitlements "$B/XPCServices/Downloader.xpc"
  sign "$B/Autoupdate"
  sign "$B/Updater.app"
  sign "$SPARKLE"
fi
for f in "$APP"/Contents/Frameworks/*.framework "$APP"/Contents/Frameworks/*.dylib; do
  [ -e "$f" ] && [ "$f" != "$SPARKLE" ] && sign "$f"
done
sign "$APP/Contents/Helpers/fondationd"
sign --entitlements "$ENT" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
if [ "$ID" = "-" ]; then
  echo "signed ad hoc (no MAC_SIGN_IDENTITY): not notarizable"
else
  echo "signed with Developer ID"
fi
