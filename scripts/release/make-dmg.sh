#!/usr/bin/env bash
# Packs Fondation.app into a compressed DMG with an /Applications link.
#   scripts/release/make-dmg.sh APP OUT.dmg
# The volume takes the app icon: a full .icns built from the Mac AppIcon.appiconset, else the
# app's own Contents/Resources/AppIcon.icns (Debug builds keep only some sizes in it).
# Signs the DMG when MAC_SIGN_IDENTITY is set.
set -euo pipefail
APP="${1:?path to Fondation.app}"
DMG="${2:?output .dmg}"
STAGE="$(mktemp -d)"
MOUNT=""
cleanup() {
  if [ -n "$MOUNT" ]; then hdiutil detach -quiet "$MOUNT" || true; fi
  rm -rf "$STAGE"
}
trap cleanup EXIT
mkdir "$STAGE/root"
ditto "$APP" "$STAGE/root/Fondation.app"
ln -s /Applications "$STAGE/root/Applications"
rm -f "$DMG"
ICONSET_SRC="$(cd "$(dirname "$0")/../.." && pwd)/apple/Apps/FondationMac/Assets.xcassets/AppIcon.appiconset"
ICNS="$APP/Contents/Resources/AppIcon.icns"
if [ -d "$ICONSET_SRC" ]; then
  mkdir "$STAGE/AppIcon.iconset"
  cp "$ICONSET_SRC"/icon_*.png "$STAGE/AppIcon.iconset/"
  iconutil -c icns "$STAGE/AppIcon.iconset" -o "$STAGE/AppIcon.icns" && ICNS="$STAGE/AppIcon.icns"
fi
if [ -f "$ICNS" ]; then
  # Volume icon: a writable image gets .VolumeIcon.icns and the custom-icon Finder flag on its
  # root, then is compressed.
  hdiutil create -quiet -volname "Fondation" -srcfolder "$STAGE/root" -fs HFS+ -format UDRW -ov "$STAGE/rw.dmg"
  MOUNT="$STAGE/mnt"
  mkdir "$MOUNT"
  hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$MOUNT" "$STAGE/rw.dmg"
  cp "$ICNS" "$MOUNT/.VolumeIcon.icns"
  xattr -wx com.apple.FinderInfo \
    "0000000000000000040000000000000000000000000000000000000000000000" "$MOUNT"
  hdiutil detach -quiet "$MOUNT"
  MOUNT=""
  hdiutil convert -quiet "$STAGE/rw.dmg" -format UDZO -o "$DMG"
else
  hdiutil create -quiet -volname "Fondation" -srcfolder "$STAGE/root" -fs HFS+ -format UDZO -ov "$DMG"
fi
if [ -n "${MAC_SIGN_IDENTITY:-}" ]; then
  codesign --force --timestamp --sign "$MAC_SIGN_IDENTITY" ${MAC_SIGN_KEYCHAIN:+--keychain "$MAC_SIGN_KEYCHAIN"} "$DMG"
fi
hdiutil verify -quiet "$DMG"
echo "built $DMG"
