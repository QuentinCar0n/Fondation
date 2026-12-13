#!/usr/bin/env bash
# Builds the macOS app (Release, universal, unsigned) with fondationd in Contents/Helpers.
#   scripts/release/build-mac-app.sh --daemon PATH --out DIR [--derived-data DIR] [--host-arch]
# Writes DIR/Fondation.app. Signing is a separate step (sign-mac-app.sh).
# Honors FONDATION_UPDATE_PUBKEY, FONDATION_APPCAST_URL, FONDATION_GIT_COMMIT (see
# xcode-stamp-info.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DAEMON="" OUT="" DD="" ARCHS="arm64 x86_64"
while [ $# -gt 0 ]; do
  case "$1" in
    --daemon) DAEMON="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --derived-data) DD="$2"; shift 2 ;;
    --host-arch) ARCHS="$(uname -m)"; shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[ -x "$DAEMON" ] || { echo "--daemon must point to a fondationd binary" >&2; exit 2; }
[ -n "$OUT" ] || { echo "--out is required" >&2; exit 2; }
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
DAEMON="$(cd "$(dirname "$DAEMON")" && pwd)/$(basename "$DAEMON")"
DD="${DD:-$ROOT/build/DerivedData}"

cd "$ROOT/apple/Apps/FondationMac"
xcodegen generate --quiet
FONDATION_EMBED_DAEMON="$DAEMON" xcodebuild \
  -project FondationMac.xcodeproj -scheme FondationMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$DD" \
  ARCHS="$ARCHS" ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO \
  build | { if command -v xcbeautify >/dev/null; then xcbeautify; else grep -E 'error:|warning: .*error|\*\* BUILD' || true; fi; }

APP="$DD/Build/Products/Release/FondationMac.app"
[ -d "$APP" ] || { echo "build failed: $APP missing" >&2; exit 1; }
rm -rf "$OUT/Fondation.app"
ditto "$APP" "$OUT/Fondation.app"
test -x "$OUT/Fondation.app/Contents/Helpers/fondationd"
echo "built $OUT/Fondation.app ($(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$OUT/Fondation.app/Contents/Info.plist"), $ARCHS)"
