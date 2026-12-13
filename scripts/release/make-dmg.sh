#!/usr/bin/env bash
# Packs Fondation.app into a compressed DMG with an /Applications link.
#   scripts/release/make-dmg.sh APP OUT.dmg
# Signs the DMG when MAC_SIGN_IDENTITY is set.
set -euo pipefail
APP="${1:?path to Fondation.app}"
DMG="${2:?output .dmg}"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/Fondation.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Fondation" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
if [ -n "${MAC_SIGN_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$MAC_SIGN_IDENTITY" ${MAC_SIGN_KEYCHAIN:+--keychain "$MAC_SIGN_KEYCHAIN"} "$DMG"
fi
hdiutil verify -quiet "$DMG"
echo "built $DMG"
