#!/usr/bin/env bash
# Builds the macOS app (Release, universal, unsigned) with fondationd in Contents/Helpers.
#   scripts/release/build-mac-app.sh --daemon PATH --vitals-helper PATH --out DIR
#     [--computer-helper PATH] [--derived-data DIR] [--host-arch]
# --vitals-helper: fondation-vitals (build-vitals-helper.sh), embedded in Contents/Helpers. Without
# it the daemon would not list the Vitals extension, so it is required.
# --computer-helper: FondationComputerHelper.app (build-computer-helper.sh), embedded in
# Contents/Helpers.
# Writes DIR/Fondation.app. Signing is a separate step (sign-mac-app.sh).
# Honors FONDATION_UPDATE_PUBKEY, FONDATION_APPCAST_URL, FONDATION_GIT_COMMIT (see
# xcode-stamp-info.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DAEMON="" OUT="" DD="" ARCHS="arm64 x86_64" COMPUTER_HELPER="" VITALS_HELPER=""
while [ $# -gt 0 ]; do
  case "$1" in
    --daemon) DAEMON="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --computer-helper) COMPUTER_HELPER="$2"; shift 2 ;;
    --vitals-helper) VITALS_HELPER="$2"; shift 2 ;;
    --derived-data) DD="$2"; shift 2 ;;
    --host-arch) ARCHS="$(uname -m)"; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ -x "$DAEMON" ] || { echo "--daemon must point to a fondationd binary" >&2; exit 2; }
if [ ! -f "$VITALS_HELPER" ] || [ ! -x "$VITALS_HELPER" ]; then
  echo "--vitals-helper must point to fondation-vitals (scripts/release/build-vitals-helper.sh)" >&2
  exit 2
fi
[ -n "$OUT" ] || { echo "--out is required" >&2; exit 2; }
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
DAEMON="$(cd "$(dirname "$DAEMON")" && pwd)/$(basename "$DAEMON")"
VITALS_HELPER="$(cd "$(dirname "$VITALS_HELPER")" && pwd)/$(basename "$VITALS_HELPER")"
if [ -n "$COMPUTER_HELPER" ]; then
  [ -x "$COMPUTER_HELPER/Contents/MacOS/FondationComputerHelper" ] ||
    { echo "--computer-helper must point to FondationComputerHelper.app" >&2; exit 2; }
  COMPUTER_HELPER="$(cd "$COMPUTER_HELPER" && pwd)"
fi
DD="${DD:-$ROOT/build/DerivedData}"

cd "$ROOT/apple/Apps/FondationMac"
xcodegen generate --quiet
FONDATION_EMBED_DAEMON="$DAEMON" FONDATION_EMBED_COMPUTER_HELPER="$COMPUTER_HELPER" \
  FONDATION_EMBED_VITALS_HELPER="$VITALS_HELPER" xcodebuild \
  -project FondationMac.xcodeproj -scheme FondationMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DD" \
  ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
  build | { if command -v xcbeautify >/dev/null; then xcbeautify; else grep -E 'error:|warning: .*error|\*\* BUILD' || true; fi; }

APP="$DD/Build/Products/Release/FondationMac.app"
[ -d "$APP" ] || { echo "build failed: $APP missing" >&2; exit 1; }
rm -rf "$OUT/Fondation.app"
ditto "$APP" "$OUT/Fondation.app"
test -x "$OUT/Fondation.app/Contents/Helpers/fondationd"
test -x "$OUT/Fondation.app/Contents/Helpers/fondation-vitals"
if [ -n "$COMPUTER_HELPER" ]; then
  test -x "$OUT/Fondation.app/Contents/Helpers/FondationComputerHelper.app/Contents/MacOS/FondationComputerHelper"
fi
echo "built $OUT/Fondation.app ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$OUT/Fondation.app/Contents/Info.plist"), $ARCHS)"
