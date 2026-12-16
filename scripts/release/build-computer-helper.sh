#!/usr/bin/env bash
# Builds FondationComputerHelper.app (apple/Tools/FondationComputerHelper): Release, universal
# (arm64 + x86_64), versioned from VERSION, signed ad hoc with the hardened runtime and its
# entitlements so a local build is valid on its own.
#   scripts/release/build-computer-helper.sh [--host-arch]
# Writes apple/Tools/FondationComputerHelper/.build/FondationComputerHelper.app and prints its
# path on stdout (build logs go to stderr). Embed it in Fondation.app with
#   scripts/release/build-mac-app.sh --computer-helper PATH
# (FONDATION_EMBED_COMPUTER_HELPER, see xcode-stamp-info.sh); sign-mac-app.sh then signs it
# again, before the app.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=scripts/release/version-lib.sh
. "$ROOT/scripts/release/version-lib.sh"
ARCHS=(--arch arm64 --arch x86_64)
while [ $# -gt 0 ]; do
  case "$1" in
    --host-arch) ARCHS=(--arch "$(uname -m)"); shift ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

PKG="$ROOT/apple/Tools/FondationComputerHelper"
NAME=FondationComputerHelper
APP="$PKG/.build/$NAME.app"
STAGE="$PKG/.build/$NAME.app.partial"
cd "$PKG"
swift build -c release --product "$NAME" "${ARCHS[@]}" >&2
BIN="$(swift build -c release --product "$NAME" "${ARCHS[@]}" --show-bin-path)/$NAME"
[ -x "$BIN" ] || { echo "build failed: $BIN missing" >&2; exit 1; }

V="$(tr -d '[:space:]' < "$ROOT/VERSION")"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS"
ditto "$BIN" "$STAGE/Contents/MacOS/$NAME"
cp "$PKG/Support/Info.plist" "$STAGE/Contents/Info.plist"
printf 'APPL????' > "$STAGE/Contents/PkgInfo"
/usr/libexec/PlistBuddy \
  -c "Set :CFBundleShortVersionString $(marketing_version "$V")" \
  -c "Set :CFBundleVersion $(build_number "$V")" \
  "$STAGE/Contents/Info.plist" >&2
plutil -lint "$STAGE/Contents/Info.plist" >&2
codesign --force --options runtime --sign - \
  --entitlements "$PKG/Support/$NAME.entitlements" "$STAGE" >&2

# New bundle, never an in-place overwrite (same reason as fondationd in xcode-stamp-info.sh).
rm -rf "$APP"
mv "$STAGE" "$APP"
echo "built $APP ($V, $(lipo -archs "$APP/Contents/MacOS/$NAME"))" >&2
echo "$APP"
