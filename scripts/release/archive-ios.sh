#!/usr/bin/env bash
# Archives FondationMobile and exports a TestFlight-ready .ipa. Nothing is uploaded.
#   APPLE_TEAM_ID=XXXXXXXXXX scripts/release/archive-ios.sh [--out DIR] [--archive-only]
# Needs Xcode signed in to the Apple Developer account of the team (Xcode > Settings > Accounts)
# and the App ID com.ultra.fondation.mobile registered for that team. Version and build number
# come from project.yml (scripts/release/bump-version.sh). Upload afterwards with Xcode
# Organizer, Transporter, or:
#   xcrun altool --upload-app -f DIR/FondationMobile.ipa -t ios --apiKey KEY_ID --apiIssuer ISSUER_ID
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/build/ios"
ARCHIVE_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --archive-only) ARCHIVE_ONLY=1; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
TEAM="${APPLE_TEAM_ID:?set APPLE_TEAM_ID to the Apple Developer team id}"
mkdir -p "$OUT"
ARCHIVE="$OUT/FondationMobile.xcarchive"

cd "$ROOT/apple/Apps/FondationMobile"
xcodegen generate --quiet
xcodebuild archive \
  -project FondationMobile.xcodeproj -scheme FondationMobile -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
  -derivedDataPath "$OUT/DerivedData" -allowProvisioningUpdates \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$TEAM"
echo "archived $ARCHIVE"
[ "$ARCHIVE_ONLY" = 1 ] && exit 0

OPTS="$OUT/ExportOptions.plist"
cp "$ROOT/packaging/ios/ExportOptions-AppStore.plist" "$OPTS"
/usr/libexec/PlistBuddy -c "Set :teamID $TEAM" "$OPTS"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT" \
  -exportOptionsPlist "$OPTS" -allowProvisioningUpdates
ls -l "$OUT"/*.ipa
echo "exported $(ls "$OUT"/*.ipa). Upload it to TestFlight with Transporter or Xcode Organizer."
