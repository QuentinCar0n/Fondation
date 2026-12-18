#!/usr/bin/env bash
# Archives FondationMobile and exports a TestFlight-ready .ipa. Nothing is uploaded.
#   [APPLE_TEAM_ID=M968YV4J8W] scripts/release/archive-ios.sh [--out DIR] [--archive-only]
# Needs Xcode signed in to the Apple Developer account of the team (Xcode > Settings > Accounts)
# and the App ID com.ultra.fondation.mobile registered for that team. On a machine without that
# sign-in (CI), set APPLE_API_KEY_PATH (.p8), APPLE_API_KEY_ID and APPLE_API_ISSUER_ID: Xcode then
# signs with an App Store Connect API key (Admin role, cloud-managed certificate and profiles).
# --derived-data DIR moves the build products (default DIR/DerivedData). Version and build number
# come from project.yml (scripts/release/bump-version.sh). Upload afterwards with Xcode
# Organizer, Transporter, or:
#   xcrun altool --upload-app -f DIR/FondationMobile.ipa -t ios --apiKey KEY_ID --apiIssuer ISSUER_ID
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/build/ios"
ARCHIVE_ONLY=0
DERIVED=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT="$2"; shift 2 ;;
    --archive-only) ARCHIVE_ONLY=1; shift ;;
    --derived-data) DERIVED="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
TEAM="${APPLE_TEAM_ID:-M968YV4J8W}"
mkdir -p "$OUT"
ARCHIVE="$OUT/FondationMobile.xcarchive"
DERIVED="${DERIVED:-$OUT/DerivedData}"
AUTH=()
if [ -n "${APPLE_API_KEY_PATH:-}" ] && [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER_ID:-}" ]; then
  AUTH=(-authenticationKeyPath "$APPLE_API_KEY_PATH" -authenticationKeyID "$APPLE_API_KEY_ID"
    -authenticationKeyIssuerID "$APPLE_API_ISSUER_ID")
fi

cd "$ROOT/apple/Apps/FondationMobile"
xcodegen generate --quiet
xcodebuild archive \
  -project FondationMobile.xcodeproj -scheme FondationMobile -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$ARCHIVE" \
  -derivedDataPath "$DERIVED" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} \
  CODE_SIGNING_ALLOWED=YES CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM="$TEAM"
echo "archived $ARCHIVE"
[ "$ARCHIVE_ONLY" = 1 ] && exit 0

OPTS="$OUT/ExportOptions.plist"
cp "$ROOT/packaging/ios/ExportOptions-AppStore.plist" "$OPTS"
/usr/libexec/PlistBuddy -c "Set :teamID $TEAM" "$OPTS"
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT" \
  -exportOptionsPlist "$OPTS" -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"}
ls -l "$OUT"/*.ipa
echo "exported $(ls "$OUT"/*.ipa). Upload it to TestFlight with Transporter or Xcode Organizer."
