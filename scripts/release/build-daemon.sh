#!/usr/bin/env bash
# Builds release fondationd binaries into an output directory.
#   scripts/release/build-daemon.sh macos-universal OUT_DIR   # arm64 + x86_64, lipo
#   scripts/release/build-daemon.sh macos-host OUT_DIR        # this Mac's architecture only
#   scripts/release/build-daemon.sh linux OUT_DIR             # this Linux machine's architecture
# Produces OUT_DIR/fondationd-<platform> (raw binary used by self-update) and
# OUT_DIR/fondationd-<platform>.tar.gz (binary + LICENSE + NOTICE + README.md).
# Honors FONDATION_UPDATE_PUBKEY, FONDATION_GIT_COMMIT, FONDATION_BUILD_VERSION, CARGO_TARGET_DIR.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
KIND="${1:?platform: macos-universal | macos-host | linux}"
OUT="${2:?output directory}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target}"
cd "$ROOT"

build() { cargo build --release --locked -p fondationd ${1:+--target "$1"}; }

case "$KIND" in
  macos-universal)
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
    build aarch64-apple-darwin
    build x86_64-apple-darwin
    NAME=fondationd-macos-universal
    lipo -create -output "$OUT/$NAME" \
      "$TARGET_DIR/aarch64-apple-darwin/release/fondationd" \
      "$TARGET_DIR/x86_64-apple-darwin/release/fondationd"
    lipo -info "$OUT/$NAME"
    ;;
  macos-host)
    export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
    build ""
    NAME="fondationd-macos-$(uname -m | sed 's/arm64/aarch64/')"
    cp "$TARGET_DIR/release/fondationd" "$OUT/$NAME"
    ;;
  linux)
    build ""
    NAME="fondationd-linux-$(uname -m | sed 's/arm64/aarch64/')"
    cp "$TARGET_DIR/release/fondationd" "$OUT/$NAME"
    ;;
  *) echo "unknown platform $KIND" >&2; exit 2 ;;
esac

chmod 755 "$OUT/$NAME"
"$OUT/$NAME" --version
STAGE="$(mktemp -d)"
cp "$OUT/$NAME" "$STAGE/fondationd"
cp LICENSE NOTICE README.md "$STAGE/" 2>/dev/null || true
tar -C "$STAGE" -czf "$OUT/$NAME.tar.gz" .
rm -rf "$STAGE"
echo "built $OUT/$NAME and $OUT/$NAME.tar.gz"
